import Foundation
import os

/// The same typed projections as a native stream search. No transport or application owner is required.
enum VortxNativeError: Error {
    case invalidResponse, superseded, unavailable
    static func diagnosticCode(_ error: Error) -> String { "invalid_response" }
}

@main private enum AppleProviderRetryTests {
    static func main() async throws {
        var failed = 0
        func check(_ ok: Bool, _ label: String) {
            if !ok { failed += 1 }
            print(ok ? "PASS" : "FAIL", label)
        }
        let installed = ["A", "B", "C"].map { VortxResourceAddon(id: $0, transportUrl: "https://\($0).invalid/manifest.json", manifest: nil) }
        let path = VortxResourceRequest(resource: .stream, type: "series", id: "episode-3")
        let meta = VortxResourceRequest(resource: .meta, type: "series", id: "show")
        var rows = try VortxResourceProjection.DetailRows(request: meta, stream: path, addons: installed)
        func row(_ slot: Int, _ result: VortxResourceGroup.Status) throws -> VortxJSON {
            let value = VortxResourceGroup(addonId: installed[slot].id, status: result,
                content: .object(["streams": .array([.object(["name": .string("Good")])])]),
                error: result == .ready ? nil : .init(code: "network"))
            return try VortxResourceProjection.entry(value, request: path, registry: installed)
        }
        rows.metaItems = []
        rows.streams = try [row(0, .ready), row(1, .error), row(2, .ready)]
        let original = rows.value
        let plan = VortxResourceProjection.StreamRetry(frame: original, slot: 1, registry: installed)
        check(plan?.request == path && plan?.addon.id == "B", "the original episode and failed installation alone are retried")
        if case .object(var fields) = original, case .object(var selected) = fields["selected"] {
            selected["onDemandProvider"] = .string("other")
            fields["selected"] = .object(selected)
            check(VortxResourceProjection.StreamRetry(frame: .object(fields), slot: 1, registry: installed) == nil,
                  "an on-demand service cannot be mistaken for a regular add-on")
        }
        let recovered = try row(1, .ready)
        let merge = plan?.merging(recovered, into: original)
        check(merge?["streams"]?.array == [rows.streams[0], recovered, rows.streams[2]] &&
              merge?["selected"] == original["selected"], "working providers retain their slots, selected title and route")
        check(VortxResourceProjection.StreamRetry(frame: original, slot: 0, registry: installed) == nil &&
              VortxResourceProjection.StreamRetry(frame: original, slot: 3, registry: installed) == nil,
              "working and nonexistent providers cannot be retried")
        check(VortxResourceProjection.StreamRetry(frame: original, slot: 1, registry: [installed[1], installed[0], installed[2]]) == nil,
              "changed installation slots are not adopted")
        check(plan?.merging(rows.streams[0], into: original) == nil && plan?.merging(rows.streams[1], into: original) == nil,
              "a failed or mismatched reply cannot replace a source")
        rows.streams[1] = recovered
        check(plan?.merging(recovered, into: rows.value) == nil, "a later original success wins")
        var newEpisode = try VortxResourceProjection.DetailRows(request: meta,
            stream: .init(resource: .stream, type: "series", id: "episode-4"), addons: installed)
        newEpisode.streams = original["streams"]!.array!
        check(plan?.merging(recovered, into: newEpisode.value) == nil, "changed selection rejects even an identical resource array")
        let transport = FixtureTransport(), fence = VortxNativeMetadataAdmissionFence()
        let session = Session(transport: transport)
        let request = UUID()
        fence.replaceRequest(request)
        let stamp = VortxNativeMetadataAdmissionFence.Stamp(installation: fence.captureInstallation(), request: request)
        let facade = Facade(frame: original, registry: installed, session: session)
        let expected = facade.selection()
        let active = OSAllocatedUnfairLock(initialState: true)
        let attempt: @Sendable () async -> Bool = {
            await facade.retryStream(slot: 1, expected: expected, admissionFence: fence, original: stamp,
                                    permitted: { active.withLock { $0 } }, current: { true })
        }
        transport.beforeDispatch.withLock { $0 = { active.withLock { $0 = false } } }
        check(await !attempt() && transport.sent.withLock { $0.isEmpty },
              "revoking a queued attempt at the transport boundary sends no request")
        transport.beforeDispatch.withLock { $0 = nil }
        active.withLock { $0 = true }
        transport.beforeReply.withLock { $0 = { active.withLock { $0 = false } } }
        check(await !attempt() && facade.metadataSnapshot(expected: expected) == original,
              "a late successful transport cannot publish after an owner change")
        active.withLock { $0 = true }
        transport.beforeReply.withLock { $0 = nil }
        check(await attempt() && facade.metadataSnapshot(expected: expected) == merge,
              "a fresh explicit retry publishes only the recovered provider")
        check(await !attempt() && transport.sent.withLock { $0 } == ["B", "B"],
              "success retires the failed slot and never requests another provider")
        check(await session.released(), "completed attempts release their temporary workers")
        let concurrent = Facade(frame: try {
            var both = rows
            both.streams = try [row(0, .ready), row(1, .error), row(2, .error)]
            return both.value
        }(), registry: installed, session: session)
        let both = concurrent.selection()
        let retry: @Sendable (Int) async -> Bool = { slot in
            await concurrent.retryStream(slot: slot, expected: both, admissionFence: fence, original: stamp,
                                         permitted: { true }, current: { true })
        }
        async let b = retry(1)
        async let c = retry(2)
        let answers = await [b, c]
        check(answers == [true, true] && concurrent.metadataSnapshot(expected: both) == merge,
              "two independent successes merge against the latest frame without dropping each other")
        fence.replaceRequest(UUID())
        let stale = Facade(frame: original, registry: installed, session: session)
        check(await !stale.retryStream(slot: 1, expected: stale.selection(), admissionFence: fence, original: stamp,
                                       permitted: { true }, current: { true }) && transport.sent.withLock { $0.count } == 4,
              "same-title Re-find invalidates the original request without sending again")
        if failed != 0 { exit(1) }
    }
}

/// A closed transport for the real bridge. Its only output is the prepared JSON
/// response. It can retire an owner before dispatch or while returning a result.
private final class FixtureTransport: VortxResourceTransport {
    final class Token: VortxResourceCancellation { func cancel() {} }
    let sent = OSAllocatedUnfairLock(initialState: [String]())
    let beforeDispatch = OSAllocatedUnfairLock<(@Sendable () -> Void)?>(initialState: nil)
    let beforeReply = OSAllocatedUnfairLock<(@Sendable () -> Void)?>(initialState: nil)
    func makeCancellation() throws -> any VortxResourceCancellation {
        beforeDispatch.withLock { $0 }?()
        return Token()
    }
    func load(_ requestJSON: String, cancellation: any VortxResourceCancellation) throws -> String {
        let wire = try JSONDecoder().decode(VortxJSON.self, from: Data(requestJSON.utf8))
        guard let addons = wire["addons"]?.array, addons.count == 1, let provider = addons[0]["id"]?.stringValue,
              wire["request"]?["resource"] == .string("stream"), wire["request"]?["id"] == .string("episode-3"),
              wire["budgetMs"] == .integer(40_000) else { throw VortxNativeError.invalidResponse }
        sent.withLock { $0.append(provider) }
        beforeReply.withLock { $0 }?()
        let group = VortxJSON.object(["addonId": .string(provider), "status": .string("ready"),
            "content": .object(["streams": .array([.object(["name": .string("Good")])])])])
        let response = VortxJSON.object(["requestId": wire["requestId"]!, "generation": wire["generation"]!,
            "request": wire["request"]!, "kind": .string("resource_result"), "cancelled": .bool(false),
            "groups": .array([group])])
        return String(decoding: try JSONEncoder().encode(response), as: UTF8.self)
    }
}

private actor Session {
    struct Lease { func withActive<T>(_ body: () -> T) throws -> T { body() } }
    enum State { case loading }
    let transport: FixtureTransport
    let lease = Lease(), epoch = UUID(), closed = false, ownerHistoryRetirementPending = false
    var screens = [String: State]()
    var bridges = [String: VortxResourceBridge]()
    var resourceBatchBridges = [String: [VortxResourceBridge]]()
    var tickets = ["meta_details": UUID()]
    var providerHealth = VortxProviderHealthMemory()
    var streamContentBudget = VortxResourceContentBudget()
    init(transport: FixtureTransport) { self.transport = transport }
    func activePresentationProfileID() throws -> String { "fixture" }
    func released() -> Bool { screens.isEmpty && bridges.isEmpty && tickets.count == 1 }
    // PRODUCTION_SESSION
}

private final class Facade: @unchecked Sendable {
    struct AcceptedNavigationReceipt: Equatable, Sendable {
        struct Owner: Equatable, Sendable { var profileID = "fixture" }
        var owner = Owner()
    }
    let lock = VortxNativeFacadeLock()
    let session: Session
    let registry: [VortxResourceAddon]
    var values: [String: VortxJSON]
    var generations = ["meta_details": UUID()]
    var pendingOwnerTransitions = 0
    init(frame: VortxJSON, registry: [VortxResourceAddon], session: Session) {
        self.registry = registry
        self.session = session
        values = ["meta_details": frame]
    }
    func acceptedNavigationIsCurrent(_ receipt: AcceptedNavigationReceipt) -> Bool { receipt == .init() }
    func publish(_ fields: [String: VortxJSON], field: String, ticket: UUID) {
        lock.withLock { if generations[field] == ticket { values[field] = fields[field] } }
    }
    func selection() -> MetadataSelectionReceipt {
        lock.withLock {
            .init(navigation: .init(), facade: ObjectIdentifier(self), ticket: generations["meta_details"]!,
                  selection: values["meta_details"]?["selected"])
        }
    }
    // PRODUCTION_FACADE
}
