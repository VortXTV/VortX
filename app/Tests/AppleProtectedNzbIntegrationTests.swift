import Foundation
import os

// Only the ABI, profile publication and linked-image discovery are synthetic.
func vortx_server_start(_ raw: UnsafePointer<CChar>) -> UnsafeMutableRawPointer? { fatalError("legacy start") }
func vortx_server_port(_ handle: UnsafeMutableRawPointer) -> UInt16 { fatalError("legacy port") }
func vortx_server_base_url(_ handle: UnsafeMutableRawPointer) -> UnsafeMutablePointer<CChar>? { fatalError("legacy URL") }
func vortx_server_stop(_ handle: UnsafeMutableRawPointer) { fatalError("legacy stop") }
func vortx_string_free(_ value: UnsafeMutablePointer<CChar>) {}

enum PlaybackSettings { static let torrentsDisabled = false }

enum LegacyWatchOwnership {
    static let epoch = OSAllocatedUnfairLock(initialState: UUID())
    static func captureApplicationEpoch() -> UUID? { epoch.withLock { $0 } }
    static func applicationEpochIsCurrent(_ original: UUID) -> Bool { epoch.withLock { $0 == original } }
}

extension CoreBridge {
    struct ReadWitness: Sendable {
        func isCurrent() -> Bool { MobileProbe.installed.withLock { $0 } }
    }
    func captureNativePlaybackReadCapability(_ target: PlaybackMutationTarget) -> ReadWitness? {
        target.generation == generation ? ReadWitness() : nil
    }
}

final class RejectingHTTP: URLProtocol, @unchecked Sendable {
    static let requests = OSAllocatedUnfairLock(initialState: 0)
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.requests.withLock { $0 += 1 }
        client?.urlProtocol(self, didFailWithError: URLError(.cancelled))
    }
    override func stopLoading() {}
}

extension UsenetProviderStore {
    static func account(_ capture: CredentialScopeRegistry.Capture) -> String? {
        CredentialScopeRegistry.shared.isCurrent(capture) ? "fixture" : nil
    }
    static func refreshAvailability() {}
}

extension Keychain {
    static func confirmedString(_ key: String) -> Read {
        confirmedRead(key, isCurrentOwner: { true })?.result ?? .failure
    }
    static func set(_ value: String?, for key: String) -> Result {
        guard let captured = confirmedRead(key, isCurrentOwner: { true }) else { return .failure }
        return compareAndSetConfirmed(captured, with: value, for: key, isCurrentOwner: { true })
    }
}

enum MobileProbe {
    struct State {
        var launches = 0, stops = 0, retires = 0, forgotten = 0
        var lookups = 0, dropLookup = 0
        var refuseForget = false
        var postOnCreate: String?
        var routes: [String] = [], operations: [String] = [], cancels: [String] = []
        var replies: [Int] = []
        var capability: String?
        var backupCapability: String?
        var budgetCapability: String?
        var budgets: [Int] = []
        var gap: String?
        var structural = #"{"missingParts":3}"#
        var eligibility: [String]?
        var accountCount = 0
        var requestedHealth = false
        var linked = true, loseStop = false, held = "", active = false
        var pause = "", abandoned = 0, dropCancels = 0
    }
    static let advertised = OSAllocatedUnfairLock<UInt32>(initialState: 7)
    static var protectedFeatures: UInt32 { advertised.withLock { $0 } }
    static let enabled = OSAllocatedUnfairLock(initialState: false)
    static let gate = OSAllocatedUnfairLock(initialState: UUID())
    static func setEnabled(_ value: Bool) {
        enabled.withLock { $0 = value }
        gate.withLock { $0 = UUID() }
        RemoteConfig.repair.withLock { if $0 != nil { $0 = UUID() } }
    }
    static let installed = OSAllocatedUnfairLock(initialState: true)
    static let state = OSAllocatedUnfairLock(initialState: State())
    static let resume = DispatchSemaphore(value: 0)
    static var snapshot: State { state.withLock { $0 } }
    static func linked() -> ProtectedNzbControl? {
        guard snapshot.linked else { return nil }
        let abi = Fixture()
        let submitted = OSAllocatedUnfairLock(initialState: Set<String>())
        return ProtectedNzbControl { data, body in
            var input = try! JSONSerialization.jsonObject(with: data) as! [String: Any]
            let op = input["op"] as! String
            let hold = state.withLock { s -> Bool in
                guard s.pause == op else { return false }
                s.pause = ""
                s.held = op
                return true
            }
            if hold { precondition(resume.wait(timeout: .now() + 5) == .success) }
            func json(_ value: [String: Any]) -> Data { try! JSONSerialization.data(withJSONObject: value) }
            if op == "start" {
                precondition((input["serverHome"] as! String).hasPrefix(ProcessInfo.processInfo.environment["VORTX_TEST_NATIVE_CACHES"]!))
                state.withLock { precondition(!$0.active); $0.launches += 1; $0.active = true }
                input["serverHome"] = "fixture"
                let started = abi.answer(json(input), body)
                var fields = ""
                if let version = snapshot.capability {
                    fields += #""selectedGapBytes":\#(version),"savedProviderEligibility":\#(version),"#
                }
                if let version = snapshot.backupCapability { fields += #""savedProviderBackup":\#(version),"# }
                if let version = snapshot.budgetCapability { fields += #""preparationBudgetMs":\#(version),"# }
                guard !fields.isEmpty else { return started }
                let ack = String(decoding: started!, as: UTF8.self)
                return Data(ack.replacingOccurrences(of: #""capabilities":{"#, with: #""capabilities":{"# + fields).utf8)
            }
            if op == "stop" {
                let lost = state.withLock { s in
                    s.stops += 1
                    if s.loseStop { s.loseStop = false; return true }
                    s.active = false
                    return false
                }
                if lost { return nil }
            }
            if op == "retire" { state.withLock { $0.retires += 1 } }
            if op == "lookup" {
                let owner = abi.state.withLock { $0.attached }
                precondition(owner > 1 && input["owner"] as? String == String(format: "%016x", owner))
                precondition(input["route"] as? String == "saved")
                let payload = try! JSONSerialization.jsonObject(with: body) as! [String: Any]
                precondition(Set(payload.keys) == ["nzbUrls", "postHashes", "servers"])
                precondition(payload["servers"] as? [String] == ["nntps://two.invalid:563/1"])
                precondition(payload["postHashes"] as? [String] == [])
                let links = payload["nzbUrls"] as! [String]
                precondition(!links.isEmpty && links.count <= 512)
                let drop = state.withLock { s in s.lookups += 1; return s.dropLookup == s.lookups }
                if drop { return nil }
                let now = Int(Date().timeIntervalSince1970)
                let answers = links.map { link -> [String: Any] in
                    ["postHash": String(repeating: "b", count: 64), "at": now - 1, "expires": now + 600,
                     "outcome": link.hasSuffix("dead") ? "dead" : "played"]
                }
                return json(["kind": "reply", "status": 200, "body": ["links": answers, "posts": []]])
            }
            if op == "forgetMemory" {
                state.withLock { $0.forgotten += 1 }
                if snapshot.refuseForget { return json(["kind": "forgotten", "scope": "device"]) }
            }
            if op == "submit" || op == "cancel" || op == "poll" || op == "abandon" {
                let owner = abi.state.withLock { $0.attached }
                precondition(owner > 1 && input["owner"] as? String == String(format: "%016x", owner))
                if op == "cancel" {
                    let id = input["operationId"] as! String
                    precondition(submitted.withLock { $0.contains(id) }, "cleanup crossed a listener")
                    let lose = state.withLock { s -> Bool in
                        s.cancels.append(id)
                        if s.dropCancels == 0 { return false }
                        s.dropCancels -= 1
                        return true
                    }
                    return lose ? nil : json(["kind": "cancelled"])
                }
                if op == "abandon" {
                    state.withLock { $0.abandoned += 1 }
                    return json(["kind": "abandoned"])
                }
                if op == "poll" { return json(["kind": "pending", "ticket": Fixture.ticket]) }
                let payload = try! JSONSerialization.jsonObject(with: body) as! [String: Any]
                precondition(input["preparationBudgetMs"] == nil)
                if snapshot.budgetCapability == "1" {
                    let budget = payload["preparationBudgetMs"] as! Int
                    let exact = try! OwnerHistoryExactJSON.Object(body)
                    precondition((1...30_000).contains(budget) && exact["preparationBudgetMs"] == Data(String(budget).utf8))
                    state.withLock { $0.budgets.append(budget) }
                } else {
                    precondition(payload["preparationBudgetMs"] == nil, "unsupported launches retain the original create body")
                }
                let first = snapshot.routes.count
                let ordinaryLaunch = ProcessInfo.processInfo.arguments.contains("--fixture-limits-consume")
                if ordinaryLaunch || ProcessInfo.processInfo.arguments.contains("--fixture-refusal") {
                    precondition(payload["fileIdx"] == nil && payload["episode"] == nil && payload["fileMustInclude"] == nil)
                } else if first < 2 {
                    precondition((payload["fileIdx"] != nil) == (first == 0))
                    precondition((payload["episode"] != nil) == (first == 0))
                    precondition(payload["fileMustInclude"] as? String == "sample")
                }
                precondition(input["freeBytes"] != nil && payload["freeBytes"] == nil && payload["route"] == nil)
                let route = input["route"] as! String
                let id = payload["operationId"] as! String
                precondition(submitted.withLock { $0.insert(id).inserted })
                let policy = payload["savedProviderEligibility"] as? [String: Any]
                if let policy {
                    precondition(route == "saved" && policy.count == 2 && policy["version"] as? Int == 1)
                }
                let ordinals = policy?["byOrdinal"] as? [String]
                if ordinals?.contains("backup") == true {
                    precondition(snapshot.capability == "1" && snapshot.backupCapability == "1")
                    let urls = payload["servers"] as! [String]
                    let expected = ordinaryLaunch ? ["backup.invalid", "primary.invalid"] :
                        ["backup-one.invalid", "blocked.invalid", "first.invalid", "metered.invalid", "backup-two.invalid", "second.invalid"]
                    precondition(urls.compactMap { URL(string: $0)?.host } == expected,
                        "provider order must stay aligned with the eligibility ordinals")
                }
                let health = payload["segmentHealth"] as? Bool == true
                let count = (payload["servers"] as? [String])?.count ?? 0
                let status = state.withLock { s in
                    s.eligibility = ordinals
                    s.requestedHealth = health
                    s.accountCount = count
                    s.routes.append(route)
                    s.operations.append(id)
                    return s.replies.isEmpty ? 200 : s.replies.removeFirst()
                }
                if status == 0 { return nil }
                if status == 202 { return json(["kind": "pending", "ticket": Fixture.ticket]) }
                if status == 502 {
                    return json(["kind": "reply", "status": status,
                                 "body": ["error": "nzb_indexer_error", "indexerCode": 501]])
                }
                if status == 200 {
                    if let hash = snapshot.postOnCreate {
                        return json(["kind": "reply", "status": 200, "body": ["key": Fixture.key, "postHash": hash]])
                    }
                    if let gap = snapshot.gap {
                        return Data(#"{"kind":"reply","status":200,"body":{"key":"\#(Fixture.key)","segmentHealth":\#(snapshot.structural),"selectedGapBytes":\#(gap)}}"#.utf8)
                    }
                    return json(["kind": "reply", "status": 200, "body": ["key": Fixture.key]])
                }
                return json(["kind": "reply", "status": status,
                             "body": ["error": status == 422 ? "selection_unmatched" : "provider_timeout"]])
            }
            return abi.answer(data, body)
        }
    }
}

/// The harness supplies the two real Info guards and the coordinator's load-token check.
@MainActor final class GapHostFixture {
    enum Phase { case active, inactive }
    enum Panel { case info }
    struct Advance { let issued: Bool }
    var panel: Panel? = .info
    var watchPartyScenePhase: Phase = .active
    var showStats = true, playbackExited = false, leftPlayback = false
    var loadFailed = false, castOwnsPlayback = false
    var pendingAdvance: Advance?
    var committedLoadToken: PlayerLoadToken? = 1
    let coordinator = SurfaceFixture()
    var curURL: URL?
    var curDebridRef: DebridPlaybackRef?

    func verify(_ ref: DebridPlaybackRef) {
        curURL = ref.url
        curDebridRef = ref
        coordinator.player = TestEngine()
        coordinator.nativePlaybackLease = ref.nativeUsenetLease
        func expect(_ count: Int?) {
            precondition(handheldMissingParts == count && tvMissingParts == count)
        }
        expect(3)
        committedLoadToken = 2; expect(nil); committedLoadToken = 1
        pendingAdvance = .init(issued: true); expect(nil); pendingAdvance = nil
        curURL = ref.url.appendingPathComponent("different"); expect(nil); curURL = ref.url
        coordinator.nativePlaybackLease = nil; expect(nil); coordinator.nativePlaybackLease = ref.nativeUsenetLease
        watchPartyScenePhase = .inactive; expect(nil); watchPartyScenePhase = .active
        showStats = false; panel = nil; expect(nil); showStats = true; panel = .info
        castOwnsPlayback = true; precondition(handheldMissingParts == nil); castOwnsPlayback = false
        loadFailed = true; expect(nil); loadFailed = false
        expect(3)
        leftPlayback = true; playbackExited = true; expect(nil)
    }
}

@main @MainActor
enum EmbeddedNzbIntegration {
    static func waitFor(_ ready: () -> Bool) async throws {
        for _ in 0..<1000 {
            if ready() { return }
            try await Task.sleep(for: .milliseconds(2))
        }
        preconditionFailure("lifecycle deadline")
    }

    static func usageChecks(saved: UsenetProviderServer, addon: FixtureStream) async throws {
        func restricted(_ value: String) throws -> UsenetProviderServer {
            var row = try JSONSerialization.jsonObject(with: JSONEncoder().encode(saved)) as! [String: Any]
            row["id"] = UUID().uuidString
            row["automaticUse"] = value
            return try JSONDecoder().decode(UsenetProviderServer.self, from: JSONSerialization.data(withJSONObject: row))
        }
        let blocked = try restricted("blocked")
        let metered = try restricted("metered")
        var disabled = saved
        disabled.enabled = false
        var updated = saved
        updated.usage = .metered
        let capture = CredentialScopeRegistry.shared.capture()
        precondition(UsenetProviderStore.save(.init(servers: [blocked, updated]), ownerCapture: capture))
        guard case .value(let raw) = Keychain.confirmedString("fixture") else { fatalError("save") }
        let encoded = UsenetProviderServerList.decode(Data(raw.utf8))
        precondition(encoded?.version == 3 && encoded?.enabledServers.map(\.usage) == [.blocked, .metered])
        var ordinaryRows = encoded!.servers
        for index in ordinaryRows.indices { ordinaryRows[index].usage = .unmetered }
        Keychain.deny(true)
        precondition(!UsenetProviderStore.save(.init(servers: ordinaryRows), ownerCapture: capture))
        Keychain.deny(false)
        guard case .value(let retained) = Keychain.confirmedString("fixture") else { fatalError("lost accounts") }
        precondition(retained == raw, "a failed edit erased the restricted accounts")
        precondition(UsenetProviderStore.save(.init(servers: ordinaryRows), ownerCapture: capture))
        guard case .value(let restored) = Keychain.confirmedString("fixture") else { fatalError("restore") }
        let compatible = UsenetProviderServerList.decode(Data(restored.utf8))
        precondition(compatible?.version == 2 && compatible?.servers == ordinaryRows)
        precondition(UsenetProviderStore.clear(ownerCapture: capture))
        let mixed = CoordinatorFixture(savedServers: [blocked, disabled, saved, metered])
        let ordinary = CoordinatorFixture(savedServers: [saved])
        let local = FixtureStream(usenetURLs: addon.usenetURLs, usenetServers: [], fileIdx: nil, fileMustInclude: nil)
        let bytes = "9223372036854775807"
        func resetWarnings() { DiagnosticsLog.warnings.withLock { $0.removeAll() } }
        func warnings() -> [String] { DiagnosticsLog.warnings.withLock { $0.filter { $0.contains("Missing parts=") } } }
        RemoteConfig.segment.withLock { $0 = true }
        for version in ["1", nil, "null", "false", "true", "0", "2", "1.0", "1e0", "{}", "[]", #""1""#] {
            MobileProbe.state.withLock { $0.capability = version; $0.budgetCapability = version; $0.gap = bytes }
            VortxNativeServer.startIfNeeded()
            try await waitFor { VortxNativeServer.publishedPort == 4123 }
            resetWarnings()
            let normal = await ordinary.resolvedPlaybackRef(for: local)
            precondition(normal?.usenetRoute == .savedNNTP && MobileProbe.snapshot.eligibility == nil)
            if version == "1" { precondition(MobileProbe.snapshot.budgets.last == 30_000) }
            precondition(MobileProbe.snapshot.requestedHealth && warnings().count == 1)
            precondition(warnings()[0].contains(bytes) == (version == "1"), "gap requires exact v1")
            guard let normal, let mounted = normal.nativeUsenetLease,
                  mounted.selectedMissingParts(for: normal.url) == 3 else {
                print("FAIL selected gaps did not reach the mounted playback source")
                exit(1)
            }
            let commands = MobileProbe.snapshot.routes.count
            GapHostFixture().verify(normal)
            precondition(mounted.selectedMissingParts(for: normal.url.appendingPathComponent("other")) == nil)
            RemoteConfig.segment.withLock { $0 = false }
            precondition(mounted.selectedMissingParts(for: normal.url) == nil)
            RemoteConfig.segment.withLock { $0 = true }
            precondition(MobileProbe.snapshot.routes.count == commands)
            mounted.close()
            precondition(mounted.selectedMissingParts(for: normal.url) == nil)
            let before = MobileProbe.snapshot.routes.count
            resetWarnings()
            let opened = await mixed.resolvedPlaybackRef(for: local, permitsUsenetFallbackCreate: true)
            if version == "1" {
                let state = MobileProbe.snapshot
                precondition(opened?.usenetRoute == .savedNNTP && state.accountCount == 3
                             && state.eligibility == ["blocked", "unmetered", "metered"], "preserve all enabled ordinals")
                precondition(!warnings().contains { $0.contains(bytes) })
                opened?.nativeUsenetLease?.close()
                let count = state.routes.count
                let denied = await CoordinatorFixture(savedServers: [blocked, metered]).resolvedPlaybackRef(for: local)
                precondition(denied == nil && MobileProbe.snapshot.routes.count == count)
                var oversized = saved
                oversized.password = String(repeating: "a", count: 1025)
                let invalid = await CoordinatorFixture(savedServers: [blocked, saved, oversized]).resolvedPlaybackRef(for: local)
                precondition(invalid == nil && MobileProbe.snapshot.routes.count == count)
                let extra = await mixed.resolvedPlaybackRef(for: addon)
                precondition(extra?.usenetRoute == .addonNNTP && MobileProbe.snapshot.eligibility == nil)
                precondition(!warnings().contains { $0.contains(bytes) })
                extra?.nativeUsenetLease?.close()
                for gap in ["0", "-1", "true", "1e2", "1e999", "1.25", #""2""#, "9223372036854775808", "null", "[]"] {
                    resetWarnings()
                    MobileProbe.state.withLock { $0.gap = gap }
                    let held = await ordinary.resolvedPlaybackRef(for: local)
                    precondition(held != nil && warnings() == ["usenet Selected media may be incomplete. Missing parts=3"])
                    held?.nativeUsenetLease?.close()
                    await UsenetNodeClient.OperationLease.settleCancels()
                }
                for report in [#"{"missingParts":0}"#, #"{"missingParts":true}"#, #"{"missingParts":2,"extra":1}"#] {
                    resetWarnings()
                    MobileProbe.state.withLock { $0.gap = "8"; $0.structural = report }
                    let held = await ordinary.resolvedPlaybackRef(for: local)
                    precondition(held != nil && warnings().isEmpty, "nested health contract remains exact")
                    precondition(held.flatMap { $0.nativeUsenetLease?.selectedMissingParts(for: $0.url) } == nil)
                    held?.nativeUsenetLease?.close()
                }
                RemoteConfig.segment.withLock { $0 = false }
                MobileProbe.state.withLock { $0.structural = #"{"missingParts":3}"# }
                let off = await ordinary.resolvedPlaybackRef(for: local)
                precondition(off != nil && !MobileProbe.snapshot.requestedHealth && warnings().isEmpty)
                precondition(off.flatMap { $0.nativeUsenetLease?.selectedMissingParts(for: $0.url) } == nil)
                off?.nativeUsenetLease?.close()
                RemoteConfig.segment.withLock { $0 = true }
                await UsenetNodeClient.OperationLease.settleCancels()
                let beforeEdit = await ordinary.resolvedPlaybackRef(for: local)!
                precondition(beforeEdit.nativeUsenetLease?.selectedMissingParts(for: beforeEdit.url) == 3)
                UsenetLocalResolver.providersChanged()
                precondition(beforeEdit.nativeUsenetLease?.selectedMissingParts(for: beforeEdit.url) == nil)
                beforeEdit.nativeUsenetLease?.close()
                let beforeViewer = await ordinary.resolvedPlaybackRef(for: local)!
                precondition(beforeViewer.nativeUsenetLease?.selectedMissingParts(for: beforeViewer.url) == 3)
                resetWarnings()
                MobileProbe.state.withLock { $0.held = ""; $0.pause = "submit" }
                let late = Task { await ordinary.resolvedPlaybackRef(for: local) }
                try await waitFor { MobileProbe.snapshot.held == "submit" }
                LegacyWatchOwnership.epoch.withLock { $0 = UUID() }
                precondition(beforeViewer.nativeUsenetLease?.selectedMissingParts(for: beforeViewer.url) == nil)
                beforeViewer.nativeUsenetLease?.close()
                MobileProbe.resume.signal()
                let retired = await late.value
                precondition(retired == nil && warnings().isEmpty, "retired owner published segment evidence")
            } else {
                precondition(opened == nil && MobileProbe.snapshot.routes.count == before,
                             "unnegotiated engine received a restricted saved group")
            }
            await UsenetNodeClient.OperationLease.settleCancels()
            VortxNativeServer.stopOnBackground()
            try await waitFor { !MobileProbe.snapshot.active }
        }
        RemoteConfig.segment.withLock { $0 = false }
        print("PASS saved account restrictions, protected capability versions and selected gap evidence")
        print("PASS selected gaps follow only the admitted URL, feature, live viewer and provider without another create")
        print("PASS both Info hosts reject a replaced load, advance, wrong lease, hidden panel, background, failure and exit")
    }

    static func backupChecks(saved: UsenetProviderServer, addon: FixtureStream) async throws {
        func row(_ host: String, _ usage: UsenetProviderServer.AutomaticUse) -> UsenetProviderServer {
            var account = saved
            account.id = UUID().uuidString
            account.host = host + ".invalid"
            account.usage = usage
            return account
        }
        guard let role = UsenetProviderServer.AutomaticUse(rawValue: "backup") else { fatalError("missing backup role") }
        var disabled = row("disabled", role)
        disabled.enabled = false
        let first = row("first", .unmetered), backup = row("backup-one", role)
        let accounts = [backup, row("blocked", .blocked), first, disabled, row("metered", .metered),
                        row("backup-two", role), row("second", .unmetered)]
        let capture = CredentialScopeRegistry.shared.capture()
        precondition(UsenetProviderStore.save(.init(servers: accounts), ownerCapture: capture))
        guard case .value(let bytes) = Keychain.confirmedString("fixture"),
              let stored = UsenetProviderServerList.decode(Data(bytes.utf8)) else { fatalError("backup save") }
        precondition(stored.version == 3 && stored.servers == accounts)
        let mixed = CoordinatorFixture(savedServers: stored.enabledServers)
        let local = FixtureStream(usenetURLs: addon.usenetURLs, usenetServers: [], fileIdx: nil, fileMustInclude: nil)
        let other: [String?] = [nil, "null", "true", "false", "0", "2", "1.0", "1e0", #""1""#, "{}", "[]"]
        var versions: [(String?, String?)] = [("1", "1"), (nil, nil)]
        for value in other { versions.append(("1", value)); versions.append((value, "1")) }
        for (eligibility, backupCapability) in versions {
            MobileProbe.state.withLock {
                $0.capability = eligibility
                $0.backupCapability = backupCapability
                $0.budgetCapability = nil
                $0.gap = nil
            }
            VortxNativeServer.startIfNeeded()
            try await waitFor { VortxNativeServer.publishedPort == 4123 }
            let before = MobileProbe.snapshot.routes.count
            let opened = await mixed.resolvedPlaybackRef(for: local, permitsUsenetFallbackCreate: true)
            let state = MobileProbe.snapshot
            if eligibility == "1" && backupCapability == "1" {
                precondition(opened?.usenetRoute == .savedNNTP && state.routes.count == before + 1 &&
                             state.eligibility == ["backup", "blocked", "unmetered", "metered", "backup", "unmetered"])
                opened?.nativeUsenetLease?.close()
                let paused = CoordinatorFixture(savedServers: [backup, row("paused", .metered), disabled])
                let denied = await paused.resolvedPlaybackRef(for: local)
                precondition(denied == nil && MobileProbe.snapshot.routes.count == state.routes.count)
                guard let session = VortxNativeServer.protectedSession, let admission = session.capture(when: { true })
                    else { fatalError("protected session") }
                let binding = try await session.binding(for: admission)
                let body = try JSONSerialization.data(withJSONObject: ["servers": [backup.nntpServerURL, first.nntpServerURL],
                                                                        "nzbUrls": addon.usenetURLs])
                let invalid: [(ProtectedNzbControl.Route, [String])] = [
                    (.addon, ["backup", "unmetered"]), (.saved, ["backup", "blocked"]),
                    (.saved, ["backup", "unmetered", "backup"]), (.saved, ["Backup", "unmetered"])
                ]
                for (route, roles) in invalid {
                    do {
                        _ = try await binding.create(route: route, body: body, requested: nil, free: nil, savedEligibility: roles)
                        preconditionFailure("invalid eligibility reached protected create")
                    } catch ProtectedNzbControl.Failure.invalid {}
                }
                precondition(MobileProbe.snapshot.routes.count == state.routes.count)
            } else {
                precondition(opened == nil && state.routes.count == before, "incompatible route received a backup")
            }
            let independent = await mixed.resolvedPlaybackRef(for: addon)
            precondition(independent?.usenetRoute == .addonNNTP && MobileProbe.snapshot.eligibility == nil &&
                         MobileProbe.snapshot.accountCount == 1)
            independent?.nativeUsenetLease?.close()
            let ordinary = await CoordinatorFixture(savedServers: [first, disabled]).resolvedPlaybackRef(for: local)
            precondition(ordinary?.usenetRoute == .savedNNTP && MobileProbe.snapshot.eligibility == nil &&
                         MobileProbe.snapshot.accountCount == 1)
            ordinary?.nativeUsenetLease?.close()
            await UsenetNodeClient.OperationLease.settleCancels()
            VortxNativeServer.stopOnBackground()
            try await waitFor { !MobileProbe.snapshot.active }
        }
        precondition(UsenetProviderStore.clear(ownerCapture: capture))
        print("PASS saved backups require both exact capabilities, a primary and a protected saved route")
    }

    static func deadlineChecks(saved: UsenetProviderServer, addon: FixtureStream) async throws {
        MobileProbe.state.withLock {
            $0.capability = nil
            $0.backupCapability = nil
            $0.budgetCapability = "1"
            $0.budgets = []
            $0.replies = [422, 422, 504, 200]
        }
        VortxNativeServer.startIfNeeded()
        try await waitFor { VortxNativeServer.publishedPort == 4123 }
        let owner = UsenetLocalResolver.captureNativeOwner().forUsenet()
        // The first saved-only route must pay for the initial foreground owner binding.
        let before = MobileProbe.snapshot.routes.count
        MobileProbe.state.withLock { $0.pause = "attach"; $0.held = "" }
        let held = Task {
            try await UsenetLocalResolver.resolveRouted(nzbURLs: addon.usenetURLs, servers: [], savedServers: [saved],
                routeTimeout: 0.1, owner: owner, ownerIsCurrent: owner.isCurrent)
        }
        try await waitFor { MobileProbe.snapshot.held == "attach" }
        try await Task.sleep(for: .milliseconds(150))
        MobileProbe.resume.signal()
        do {
            _ = try await held.value
            preconditionFailure("late binding received a fresh budget")
        } catch UsenetNodeClient.ClientError.nativeUnavailable {}
        precondition(MobileProbe.snapshot.routes.count == before)
        let opened = try await UsenetLocalResolver.resolveRouted(
            nzbURLs: addon.usenetURLs, servers: addon.usenetServers, savedServers: [saved],
            selection: .init(fileIdx: 1, fileMustInclude: "sample", episode: .init(season: 2, episode: 3), absoluteEpisode: 27),
            onAttempt: { _, reason, _ in
                if reason.contains("retry") { Thread.sleep(forTimeInterval: 0.1) }
            }, routeTimeout: 10, owner: owner, ownerIsCurrent: owner.isCurrent)
        let state = MobileProbe.snapshot
        precondition(opened?.route == .savedNNTP && state.routes.suffix(4) == ["addon", "addon", "addon", "saved"])
        let ms = state.budgets
        precondition(ms.count == 4 && ms[0] <= 10_000 && ms[1] < ms[0] && ms[2] < ms[1] && ms[3] > ms[2] && ms[3] <= 10_000,
                     "both selector retries spend the first allowance and the saved route starts a fresh one")
        opened?.nativeLease?.close()
        await UsenetNodeClient.OperationLease.settleCancels()
        do {
            _ = try await UsenetLocalResolver.resolveRouted(
                nzbURLs: addon.usenetURLs, servers: addon.usenetServers, savedServers: [saved],
                onAttempt: { _, reason, _ in if reason == "ready" { Thread.sleep(forTimeInterval: 0.55) } },
                routeTimeout: 0.5, owner: owner, ownerIsCurrent: owner.isCurrent)
            preconditionFailure("protected ready delivered after expiry")
        } catch UsenetNodeClient.ClientError.nativeUnavailable {}
        await UsenetNodeClient.OperationLease.settleCancels()
        let late = MobileProbe.snapshot
        precondition(late.operations.count == state.operations.count + 1 && late.cancels.contains(late.operations.last!),
                     "late readiness cancels its operation without spending the saved provider")
        VortxNativeServer.stopOnBackground()
        try await waitFor { !MobileProbe.snapshot.active }
        print("PASS protected preparation budget, exact capability, selector retries and independent saved route")
    }

    // Each invocation is a new process. The only shared state is an isolated cache directory.
    static func localLaunch(_ mode: String) async throws {
        let profile = UUID(uuidString: "20000000-0000-0000-0000-000000000000")!
        ProfileStore.shared.activeID = profile
        var primary = UsenetProviderServer(id: "a", name: "A", host: "primary.invalid", port: 563,
                                           username: "fixture", password: "sample", maxConnections: 2, useSSL: true)
        var backup = primary
        backup.id = "b"
        backup.host = "backup.invalid"
        backup.usage = .backup
        let servers = [backup, primary]
        let capture = CredentialScopeRegistry.shared.capture()
        func request() -> Bool { VortxNativeServer.requestLimits(capture, servers: servers) }
        if mode == "--fixture-limits-request" {
            precondition(VortxNativeServer.protectedSession == nil && !request())
            MobileProbe.setEnabled(true)
            MobileProbe.state.withLock { $0.linked = false }
            precondition(!request())
            MobileProbe.state.withLock { $0.linked = true }
            for insufficient: UInt32 in [0, 1, 2, 4] {
                MobileProbe.advertised.withLock { $0 = insufficient }
                precondition(!request(), "missing backup capability")
            }
            MobileProbe.advertised.withLock { $0 = 7 }
            ProfileStore.shared.active?.isKids = true
            precondition(!request())
            ProfileStore.shared.active?.isKids = false
            ProfileStore.shared.needsPicker = true
            precondition(!request())
            ProfileStore.shared.needsPicker = false
            var other = capture
            other.scope = .signedOutDevice
            precondition(!VortxNativeServer.requestLimits(other, servers: servers))
            precondition(!VortxNativeServer.requestLimits(capture, servers: [backup]))
            precondition(!VortxNativeServer.requestLimits(capture, servers: [primary]))
            primary.useSSL = false
            precondition(!VortxNativeServer.requestLimits(capture, servers: [backup, primary]))
            precondition(request() && VortxNativeServer.hasRequestedLimits(capture, servers: servers))
            precondition(VortxNativeServer.cancelLimits(capture, servers: servers))
            precondition(!VortxNativeServer.hasRequestedLimits(capture, servers: servers))
            precondition(request() && VortxNativeServer.protectedSession == nil && MobileProbe.snapshot.launches == 0)
            let path = ProcessInfo.processInfo.environment["VORTX_TEST_NATIVE_CACHES"]!
            let marker = URL(fileURLWithPath: path).appendingPathComponent("usenet-next-launch")
            let original = try Data(contentsOf: marker)
            var payload = try JSONSerialization.jsonObject(with: original) as! [String: Any]
            precondition(Set(payload.keys) == ["created", "required", "fingerprint"] && payload["required"] as? Int == 3)
            for offset in [-43201.0, 3600.0] {
                payload["created"] = Date.timeIntervalSinceReferenceDate + offset
                try JSONSerialization.data(withJSONObject: payload).write(to: marker)
                precondition(!VortxNativeServer.hasRequestedLimits(capture, servers: servers))
            }
            try original.write(to: marker)
            print("PASS explicit local request, expiry and cancellation without an in-process listener change")
            return
        }
        if mode == "--fixture-limits-revoked" {
            MobileProbe.setEnabled(false)
            precondition(VortxNativeServer.protectedSession == nil, "a revoked request cannot replace the ordinary listener")
            MobileProbe.setEnabled(true)
            precondition(!VortxNativeServer.hasRequestedLimits(capture, servers: servers))
            print("PASS an intervening off switch consumes the request and keeps the ordinary listener")
            return
        }
        MobileProbe.setEnabled(true)
        if mode == "--fixture-limits-spent" {
            precondition(VortxNativeServer.protectedSession == nil)
            print("PASS the launch authorisation cannot be replayed")
            return
        }
        precondition(VortxNativeServer.protectedSession != nil)
        precondition(!VortxNativeServer.hasRequestedLimits(capture, servers: servers))
        MobileProbe.state.withLock { $0.capability = "1"; $0.backupCapability = "1" }
        VortxNativeServer.startIfNeeded()
        try await waitFor { VortxNativeServer.publishedPort == 4123 }
        let local = FixtureStream(usenetURLs: ["https://fixture.invalid/example"], usenetServers: [],
                                  fileIdx: nil, fileMustInclude: nil)
        func attempt(_ rows: [UsenetProviderServer]) async -> DebridPlaybackRef? {
            await CoordinatorFixture(savedServers: rows).resolvedPlaybackRef(for: local)
        }
        ProfileStore.shared.activeID = UUID()
        let wrongViewer = await attempt(servers)
        ProfileStore.shared.activeID = profile
        let reordered = await attempt([primary, backup])
        let approvedOwner = UsenetLocalResolver.captureNativeOwner().forUsenet()
        ProfileStore.shared.active?.isKids = true
        let stale = await approvedOwner.isCurrent()
        precondition(!stale, "a child profile inherited a previously captured approval")
        let child = await attempt(servers)
        ProfileStore.shared.active?.isKids = false
        precondition(wrongViewer == nil && reordered == nil && child == nil && MobileProbe.snapshot.routes.isEmpty)
        let revived = await approvedOwner.isCurrent()
        precondition(!revived, "child to adult must not revive a pending request")
        let beforePicker = UsenetLocalResolver.captureNativeOwner().forUsenet()
        ProfileStore.shared.needsPicker = true
        ProfileStore.shared.needsPicker = false
        let replay = await beforePicker.isCurrent()
        precondition(!replay, "the picker retires a request even for the same viewer")
        let opened = await attempt(servers)
        precondition(opened?.usenetRoute == .savedNNTP && MobileProbe.snapshot.eligibility == ["backup", "unmetered"])
        opened?.nativeUsenetLease?.close()
        await UsenetNodeClient.OperationLease.settleCancels()
        MobileProbe.setEnabled(false)
        let killed = await attempt(servers)
        precondition(killed == nil && MobileProbe.snapshot.routes.count == 1)
        VortxNativeServer.stopOnBackground()
        try await waitFor { !MobileProbe.snapshot.active }
        print("PASS single-launch restricted routing, exact list and profile, child and kill switch")
    }

    static func history(_ http: URLSession) async throws {
        let suite = "test.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let memory = UsenetReleaseMemory(defaults: defaults, nativeFeatures: 1)
        let session = VortxNativeServer.protectedSession!
        let saved = UsenetProviderServer(name: "Fixture", host: "two.invalid", port: 563, username: "fixture",
                                         password: "example", maxConnections: 2, useSSL: true)
        let lookups = UsenetReleaseLookups(memory: memory, endpoint: { fatalError("legacy endpoint") },
            captureServers: {
                let credential = CredentialScopeRegistry.shared.capture()
                return {
                    precondition(CredentialScopeRegistry.shared.isCurrent(credential))
                    return UsenetProviderServerList.lookupURLs([saved])
                }
            }, session: http)
        let started = MobileProbe.snapshot
        let opened = "https://fixture.invalid/opened", dead = "https://fixture.invalid/dead"
        let links = [opened, dead, opened]
        memory.setReleaseOutcomes(false)
        lookups.ask(nzbURLs: links, list: "disabled")
        await lookups.settled()
        memory.recordPlayed(nzbURLs: links, postHash: nil)
        await memory.savesWritten()
        guard defaults.data(forKey: UsenetReleaseMemory.storeKey) == nil,
              MobileProbe.snapshot.lookups == started.lookups else {
            FileHandle.standardError.write(Data("FAIL disabled protected history wrote a legacy playback mark or issued a lookup\n".utf8))
            exit(1)
        }
        memory.setReleaseOutcomes(true)
        lookups.ask(nzbURLs: links, list: "first")
        await lookups.settled()
        guard memory.verdict(forNZBURLs: [opened]) == .opened, memory.verdict(forNZBURLs: [dead]) == .dead else {
            FileHandle.standardError.write(Data("FAIL protected source list ignored direct saved outcomes\n".utf8))
            exit(1)
        }
        precondition(memory.verdict(forNZBURLs: [opened, dead]) != .dead)
        precondition(memory.snapshot().verdict(forNZBURLs: [opened], includesMissing: false) == nil)
        lookups.ask(nzbURLs: links, list: "first")
        await lookups.settled()
        let after = MobileProbe.snapshot
        precondition(after.lookups == started.lookups + 1 && after.operations == started.operations &&
                     after.launches == started.launches && after.retires == started.retires)
        precondition(RejectingHTTP.requests.withLock { $0 } == 0)
        print("PASS protected saved source history on the existing binding without HTTP, create or new listener")

        var restricted = saved
        restricted.usage = .metered
        for servers in [[], UsenetProviderServerList.lookupURLs([saved, restricted]),
                        [saved.nntpServerURL, "nntp://invalid"], Array(repeating: saved.nntpServerURL, count: 17)] {
            let blocked = UsenetReleaseLookups(memory: memory, endpoint: { fatalError("fallback") },
                                               servers: { servers }, session: http)
            blocked.ask(nzbURLs: links, list: "incomplete")
            await blocked.settled()
        }
        precondition(MobileProbe.snapshot.lookups == after.lookups)
        let request = UsenetNodeClient.outcomeLookup(nzbURLs: [opened], postHashes: [], servers: [saved.nntpServerURL])
        let hash = String(repeating: "7", count: 64), now = Int(Date().timeIntervalSince1970)
        for entry in [
            #""outcome":"dead","outcome":"played","at":\#(now),"expires":\#(now+30)"#,
            #""outcome":"dead","at":true,"expires":\#(now+30)"#,
            #""outcome":"dead","at":\#(now+60),"expires":\#(now+80)"#,
            #""outcome":"played","at":\#(now),"expires":\#(now+90*86400)"#,
            #""outcome":"dead","at":\#(now),"expires":\#(now+30),"deadHint":{"at":1,"expires":2}"#
        ] {
            let body = Data(#"{"links":[{"postHash":"\#(hash)",\#(entry)}],"posts":[]}"#.utf8)
            precondition(UsenetNodeClient.ownerOutcomes(.init(status: 200, body: body), for: request) == nil)
        }
        print("PASS incomplete saved providers and ambiguous, contradictory or unbounded evidence rejected")

        let batch = (0...512).map { "https://fixture.invalid/batch/\($0)" }
        MobileProbe.state.withLock { $0.dropLookup = $0.lookups + 2 }
        lookups.ask(nzbURLs: batch, list: "many")
        await lookups.settled()
        precondition(MobileProbe.snapshot.lookups == after.lookups + 2 && memory.verdict(forNZBURLs: [batch[0]]) == nil)
        lookups.ask(nzbURLs: batch, list: "many")
        await lookups.settled()
        precondition(memory.verdict(forNZBURLs: [batch[0]]) == .opened &&
                     memory.verdict(forNZBURLs: [batch[512]]) == .opened)
        let long = (0..<300).map { "https://fixture.invalid/\($0)/" + String(repeating: "x", count: 7900) }
        let count = MobileProbe.snapshot.lookups
        lookups.ask(nzbURLs: long, list: "long")
        await lookups.settled()
        precondition(MobileProbe.snapshot.lookups == count + 2 && memory.verdict(forNZBURLs: [long[299]]) == .opened)
        print("PASS no partial batch publication, retry, 512-entry and 2 MiB wire limits")

        let owner = UsenetLocalResolver.captureNativeOwner().forUsenet()
        let mount = try await UsenetLocalResolver.resolveRouted(nzbURLs: [opened], servers: [], savedServers: [saved],
            selection: .init(fileIdx: 7), releaseMemory: memory, owner: owner, ownerIsCurrent: owner.isCurrent)!
        precondition(memory.staleEngineLinks().contains(UsenetReleaseMemory.linkKey(opened)))
        precondition(memory.snapshot().verdict(forNZBURLs: [opened], fileIdx: 7) == nil)
        memory.recordFirstFrame(playbackURL: mount.url.absoluteString, nzbURLs: [opened], fileIdx: 7)
        precondition(memory.snapshot().verdict(forNZBURLs: [opened], fileIdx: 7) == .played)
        precondition(memory.snapshot().verdict(forNZBURLs: [opened], fileIdx: 8) == nil)
        lookups.ask(nzbURLs: links, list: "again")
        await lookups.settled()
        precondition(memory.snapshot().verdict(forNZBURLs: [opened], fileIdx: 7) == .played)
        mount.nativeLease?.close()
        await UsenetNodeClient.OperationLease.settleCancels()
        await memory.savesWritten()
        precondition(defaults.data(forKey: UsenetReleaseMemory.storeKey) == nil)
        precondition(memory.knownPostHashes(forNZBURLs: links) == [nil, nil, nil])
        print("PASS protected exact first frame stays in memory, never enters defaults or reusable legacy posts")

        for (caseID, hash) in ["b", "b", "a", ""].enumerated() {
            let first = "https://fixture.invalid/first/\(caseID)"
            MobileProbe.state.withLock { $0.postOnCreate = hash.isEmpty ? nil : String(repeating: hash, count: 64) }
            let selected = try await UsenetLocalResolver.resolveRouted(nzbURLs: [first], servers: [], savedServers: [saved],
                selection: .init(fileIdx: 8), releaseMemory: memory, owner: owner, ownerIsCurrent: owner.isCurrent)!
            func frame() { memory.recordFirstFrame(playbackURL: selected.url.absoluteString, nzbURLs: [first], fileIdx: 8) }
            if caseID == 0 { frame() }
            lookups.ask(nzbURLs: [first], list: caseID)
            await lookups.settled()
            if caseID != 0 { frame() }
            let verdict = memory.snapshot().verdict(forNZBURLs: [first], fileIdx: 8)
            guard verdict == (hash == "b" ? .played : .opened) else {
                FileHandle.standardError.write(Data("FAIL first play lost the direct post identity or followed a redirect\n".utf8))
                exit(1)
            }
            selected.nativeLease?.close()
            await UsenetNodeClient.OperationLease.settleCancels()
        }
        MobileProbe.state.withLock { $0.postOnCreate = nil }
        precondition(memory.knownPostHashes(forNZBURLs: links) == [nil, nil, nil])
        await memory.savesWritten()
        precondition(defaults.data(forKey: UsenetReleaseMemory.storeKey) == nil)
        print("PASS first-play direct hash survives either frame order, unidentified and changed mappings cannot claim a frame")

        let previous = memory.snapshot()
        let action = session.captureForget(when: { true })
        let receipt = OSAllocatedUnfairLock<Bool?>(initialState: nil)
        MobileProbe.state.withLock { $0.pause = "lookup"; $0.held = ""; $0.refuseForget = true }
        lookups.ask(nzbURLs: links, list: "racing")
        try await waitFor { MobileProbe.snapshot.held == "lookup" }
        precondition(action { result in receipt.withLock { $0 = result } })
        precondition(previous.isEmpty && session.readableHistory == nil)
        memory.forgetPendingDiskConfirmation()
        let debt = memory.owedEngineForget
        precondition(debt != nil)
        MobileProbe.resume.signal()
        await lookups.settled()
        try await waitFor { receipt.withLock { $0 != nil } }
        precondition(receipt.withLock { $0 == false } && session.readableHistory == nil)
        let beforeRetry = MobileProbe.snapshot.lookups
        lookups.ask(nzbURLs: links, list: "blocked")
        await lookups.settled()
        precondition(memory.snapshot().isEmpty && MobileProbe.snapshot.lookups == beforeRetry)
        MobileProbe.state.withLock { $0.refuseForget = false }
        precondition(action { result in receipt.withLock { $0 = result } })
        try await waitFor { receipt.withLock { $0 == true } }
        precondition(session.readableHistory != nil && previous.isEmpty)
        lookups.ask(nzbURLs: links, list: "blocked")
        await lookups.settled()
        precondition(memory.verdict(forNZBURLs: [opened]) == .opened &&
                     memory.owedEngineForget == debt && UsenetReleaseMemory(defaults: defaults).owedEngineForget == debt)
        print("PASS erase revokes reads immediately, failed acknowledgement quarantines, explicit retry settles memory only")

        let oldBook = memory.snapshot(), oldProof = session.readableHistory!
        let changes = OSAllocatedUnfairLock(initialState: 0)
        let observer = NotificationCenter.default.addObserver(forName: UsenetReleaseMemory.didChange, object: nil,
                                                               queue: nil) { _ in
            _ = memory.revision
            _ = session.readableHistory
            changes.withLock { $0 += 1 }
        }
        MobileProbe.state.withLock { $0.pause = "lookup"; $0.held = "" }
        lookups.ask(nzbURLs: links, list: "unchanged")
        try await waitFor { MobileProbe.snapshot.held == "lookup" }
        UsenetLocalResolver.providersChanged()
        NotificationCenter.default.removeObserver(observer)
        precondition(changes.withLock { $0 > 0 } && oldBook.isEmpty && memory.revision != oldBook.revision)
        MobileProbe.resume.signal()
        await lookups.settled()
        precondition(memory.snapshot().isEmpty && !action { _ in fatalError("old settings owner") })
        let reentered = UsenetLocalResolver.captureNativeOwner().forUsenet()
        let fresh = try await UsenetLocalResolver.resolveRouted(nzbURLs: [opened], servers: [], savedServers: [saved],
            releaseMemory: memory, owner: reentered, ownerIsCurrent: reentered.isCurrent)!
        fresh.nativeLease?.close()
        await UsenetNodeClient.OperationLease.settleCancels()
        lookups.ask(nzbURLs: links, list: "unchanged")
        await lookups.settled()
        let newRevision = memory.revision
        memory.ownerAttempt(oldProof, generation: memory.engineGeneration, nzbURLs: links)
        precondition(memory.revision == newRevision && memory.verdict(forNZBURLs: [dead]) == .dead)
        print("PASS equivalent provider save notifies outside locks, retires detached ranking and rejects superseded writes")

        let valid = "https://fixture.invalid/valid"
        lookups.ask(nzbURLs: [valid, valid + String(repeating: "x", count: 8200)], list: "mixed")
        await lookups.settled()
        guard memory.verdict(forNZBURLs: [valid]) == .opened else {
            FileHandle.standardError.write(Data("FAIL oversized unrelated link disabled eligible history\n".utf8))
            exit(1)
        }

        let beforeChange = memory.snapshot()
        let viewerAction = session.captureForget(when: { true })
        MobileProbe.state.withLock { $0.pause = "lookup"; $0.held = "" }
        lookups.ask(nzbURLs: links, list: "last")
        try await waitFor { MobileProbe.snapshot.held == "lookup" }
        ProfileStore.shared.needsPicker = true
        ProfileStore.shared.needsPicker = false
        MobileProbe.resume.signal()
        await lookups.settled()
        precondition(beforeChange.isEmpty && memory.snapshot().isEmpty && session.readableHistory == nil)
        guard memory.revision != beforeChange.revision else {
            FileHandle.standardError.write(Data("FAIL detached source ranking accepted the retired history revision\n".utf8))
            exit(1)
        }
        precondition(!viewerAction { _ in fatalError("old viewer erased new history") })
        precondition(RejectingHTTP.requests.withLock { $0 } == 0)
        print("PASS picker round trip rejects late outcomes and stale settings taps")
    }

    static func main() async throws {
        if ProcessInfo.processInfo.arguments.contains("--fixture-recovery") {
            try await AppleDownloadRepairTests.run()
            return
        }
        if let mode = ProcessInfo.processInfo.arguments.first(where: { $0.hasPrefix("--fixture-limits-") }) {
            try await localLaunch(mode)
            return
        }
        if !ProcessInfo.processInfo.arguments.contains("--vortx-protected-usenet-control") {
            MobileProbe.setEnabled(true)
            precondition(VortxNativeServer.protectedSession == nil)
            // Simulate a legacy tap paused before reading the saved list. Its
            // now-empty snapshot cannot turn the earlier tap into cloud consent.
            let capture = CredentialScopeRegistry.shared.capture()
            let gate = FixtureWarmGate()
            let coordinator = CoordinatorFixture(warmGate: gate)
            let cloudOnly = FixtureStream(usenetURLs: ["https://fixture.invalid/example"],
                                          usenetServers: [], fileIdx: nil, fileMustInclude: nil)
            let saved = UsenetProviderServer(name: "Saved", host: "news.invalid", port: 563,
                                             username: "fixture", password: "sample", maxConnections: 2, useSSL: true)
            precondition(UsenetProviderStore.save(.init(servers: [saved]), ownerCapture: capture))
            let before = await FixtureCloudResolver.shared.calls
            let pending = Task { await coordinator.resolveExplicitUsenetPlayback(for: cloudOnly) }
            while !(await gate.entered) { await Task.yield() }
            precondition(UsenetProviderStore.clear(ownerCapture: capture))
            await gate.release()
            _ = await pending.value
            let after = await FixtureCloudResolver.shared.calls
            precondition(after == before, "a legacy tap outlived its provider list")
            let unguarded = UsenetLocalResolver.captureNativeOwner()
            let guarded = unguarded.forUsenet()
            precondition(guarded.displayCurrent?() == true)
            ProfileStore.shared.needsPicker = true
            ProfileStore.shared.needsPicker = false
            let next = UsenetLocalResolver.captureNativeOwner().forUsenet()
            precondition(next.displayCurrent?() == true)
            ProfileStore.shared.active?.isKids = true
            ProfileStore.shared.active?.isKids = false
            let stillPlayable = await guarded.isCurrent()
            guard stillPlayable, guarded.displayCurrent?() == false, next.displayCurrent?() == false else {
                FileHandle.standardError.write(Data("FAIL legacy advisory survived a picker or child transition\n".utf8))
                exit(1)
            }
            print("PASS picker and same-ID child changes retire legacy advisories without changing playback")
            precondition(UsenetProviderStore.save(.init(servers: [saved]), ownerCapture: capture))
            let unaffected = await unguarded.isCurrent()
            let revoked = await guarded.isCurrent()
            precondition(unaffected && !revoked, "provider edits invalidate only Usenet")
            print("PASS remote flag cannot opt in a legacy process and provider edits retire legacy taps")
            return
        }
        if ProcessInfo.processInfo.arguments.contains("-stremiox-no-server") {
            VortxNativeServer.startIfNeeded()
            VortxNativeServer.stop()
            precondition(MobileProbe.snapshot.launches == 0 && VortxNativeServer.publishedPort == nil)
            print("PASS opt-in honours server disable")
            return
        }
        let coordinator = CoordinatorFixture()
        let stream = FixtureStream(usenetURLs: ["https://fixture.invalid/example"],
                                   usenetServers: ["nntps://fixture:example@one.invalid:563/2"],
                                   fileIdx: 1, fileMustInclude: "sample")
        func attempt() async -> DebridPlaybackRef? {
            await coordinator.resolvedPlaybackRef(for: stream, episode: .init(season: 1, episode: 3),
                permitsProviderCreate: true, permitsUsenetFallbackCreate: true)
        }
        let cloud = FixtureCloudResolver.shared
        let original = await cloud.calls
        VortxNativeServer.startIfNeeded()
        VortxNativeServer.startIfNeeded()
        try await waitFor { VortxNativeServer.publishedPort == 4123 }
        precondition(MobileProbe.snapshot.launches == 1 && StremioServer.usenetEndpoint == nil)
        let rejecting = URLSessionConfiguration.ephemeral
        rejecting.protocolClasses = [RejectingHTTP.self]
        let http = URLSession(configuration: rejecting)
        defer { http.invalidateAndCancel() }
        if ProcessInfo.processInfo.arguments.contains("--fixture-history") {
            let suite = "test.\(UUID().uuidString)"
            let defaults = UserDefaults(suiteName: suite)!
            defer { defaults.removePersistentDomain(forName: suite) }
            let memory = UsenetReleaseMemory(defaults: defaults, nativeFeatures: 1)
            let unbound = UsenetReleaseLookups(memory: memory, endpoint: { fatalError("legacy bootstrap") },
                                               servers: { fatalError("bootstrap read") }, session: http)
            unbound.ask(nzbURLs: stream.usenetURLs, list: "bootstrap")
            await unbound.settled()
            precondition(MobileProbe.snapshot.lookups == 0 && MobileProbe.snapshot.retires == 0)
        }
        let base = VortxNativeServer.publishedBaseURL!
        let lookup = UsenetNodeClient.outcomeLookup(nzbURLs: stream.usenetURLs, postHashes: [], servers: [])
        _ = await UsenetNodeClient.releaseOutcomesLookup(base: base, lookup: lookup, session: http)
        _ = await UsenetNodeClient.releaseOutcomesForget(base: base, session: http)
        let posted = try? await UsenetNodeClient.createStream(base: base, nzbURLs: stream.usenetURLs,
            servers: stream.usenetServers, session: http, timeout: 1, ownerIsCurrent: { true })
        precondition(posted == nil && RejectingHTTP.requests.withLock { $0 } == 0)
        let disabled = await attempt()
        precondition(disabled == nil && MobileProbe.snapshot.routes.isEmpty)
        MobileProbe.setEnabled(true)
        if ProcessInfo.processInfo.arguments.contains("--fixture-refusal") {
            let title = "tt-fixture"
            let scope = CoreBridge.shared.indexerRefusalScope(for: title)!
            let addon = FixtureStream(usenetURLs: stream.usenetURLs, usenetServers: stream.usenetServers,
                                      fileIdx: nil, fileMustInclude: nil)
            var native = addon
            native.indexerEvidence = UsenetIndexerRefusals.evidence(scope: scope,
                provider: UsenetIndexerRefusals.provider(scope: scope, id: "local"), link: stream.usenetURLs[0])
            let issued = native, history = UsenetIndexerRefusals.shared
            MobileProbe.state.withLock { $0.replies = [502, 502, 502] }
            let message = UsenetFailureMessage.forLocalReason("http_502_nzb_indexer_error_code_501")!
            let first = await coordinator.resolveExplicitUsenetPlayback(for: addon, titleID: title)
            guard first == .failed(message), history.revision == 0 else {
                print("FAIL unverified add-on refusal"); exit(1)
            }
            print("PASS an unverified add-on keeps the refusal message without recording a penalty")
            let second = await coordinator.resolveExplicitUsenetPlayback(for: issued, titleID: title)
            guard second == .failed(message), history.snapshot(for: scope).penalizes(issued) else {
                print("FAIL protected indexer refusal"); exit(1)
            }
            print("PASS explicit protected refusal reaches only the issued indexer")
            let gate = FixtureWarmGate(), held = CoordinatorFixture(warmGate: gate)
            let pending = Task { await held.resolveExplicitUsenetPlayback(for: issued, titleID: title) }
            while !(await gate.entered) { await Task.yield() }
            CoreBridge.shared.indexerRevision += 1
            await gate.release()
            let late = await pending.value
            guard late == .failed(message), history.revision == 1, MobileProbe.snapshot.routes.count == 3,
                  RejectingHTTP.requests.withLock({ $0 }) == 0 else {
                print("FAIL late or repeated indexer refusal"); exit(1)
            }
            print("PASS indexer revision changed while a tap was pending, no extra attempts or inherited refusal")
            VortxNativeServer.stop()
            return
        }
        MobileProbe.state.withLock { $0.replies = [422, 200] }
        let ref = await attempt()
        guard let ref, let lease = ref.nativeUsenetLease else { fatalError("no protected stream") }
        precondition(ref.url.absoluteString == "http://127.0.0.1:4123/nzb/stream?key=\(Fixture.key)")
        precondition(MobileProbe.snapshot.routes == ["addon", "addon"] && MobileProbe.snapshot.retires == 1)
        precondition(MobileProbe.snapshot.operations.last == lease.id && Set(MobileProbe.snapshot.operations).count == 2)
        let surface = SurfaceFixture()
        precondition(!UsenetNodeClient.PlaybackSource.incoming(nil).admits(ref.url, mounted: lease))
        precondition(UsenetNodeClient.PlaybackSource.incoming(lease).admits(ref.url, mounted: nil))
        precondition(!UsenetNodeClient.OperationLease.admitsMedia(
            URL(string: "http://127.0.0.1:4123/nzb/stream?key=wrong")!, lease: lease))
        for alias in ["localhost", "[::1]"] {
            precondition(!UsenetNodeClient.OperationLease.admitsMedia(
                URL(string: "http://\(alias):4123/nzb/stream?key=\(Fixture.key)")!, lease: lease))
        }
        surface.playUrl = ref.url
        surface.nativePlaybackLease = lease
        precondition(surface.playUrl == ref.url)
        let engines = [MPVMetalViewController() as TestEngine, AVPlayerEngineController()]
        var received = 0
        surface.onPropertyChange = { _, _, _, _ in received += 1 }
        for engine in engines {
            surface.player = engine
            engine.nativeMediaAdmission = UsenetNodeClient.OperationLease.nativeAdmission(for: ref.url, lease: lease)
            surface.propertyChange(propertyName: "time", data: nil, loadToken: 1)
            surface.propertyChange(propertyName: "stale", data: nil, loadToken: 2)
        }
        precondition(received == 2)
        let delayed = DelayedMountFixture()
        delayed.playUrl = surface.playUrl
        delayed.nativePlaybackLease = surface.nativePlaybackLease
        delayed.mount()
        precondition(delayed.loaded == ref.url)
        delayed.acceptedPlaybackLease = lease
        let av = AVAdmissionFixture()
        av.nextNativeMediaAdmission = UsenetNodeClient.OperationLease.nativeAdmission(for: ref.url, lease: lease)
        precondition(av.admitNativeLoad(ref.url))
        av.lastLoadURL = ref.url
        precondition(av.pendingLoadIsCurrent(loadToken: 1, generation: 1))
        delayed.loaded = nil
        lease.close()
        lease.close()
        delayed.mount()
        precondition(surface.playUrl == nil && delayed.loaded == nil, "closed lease reached a new controller")
        precondition(!av.pendingLoadIsCurrent(loadToken: 1, generation: 1) && !av.admitNativeLoad(ref.url),
                     "delayed attach or seek reused a revoked source")
        await UsenetNodeClient.OperationLease.settleCancels()
        precondition(MobileProbe.snapshot.cancels == [lease.id])
        MobileProbe.state.withLock { $0.replies = [504] }
        let denied = await attempt()
        let afterFailure = await cloud.calls
        precondition(denied == nil && afterFailure == original)
        let saved = UsenetProviderServer(name: "Fixture", host: "two.invalid", port: 563, username: "fixture",
                                         password: "example", maxConnections: 2, useSSL: true)
        let own = CoordinatorFixture(savedServers: [saved])
        MobileProbe.state.withLock { $0.replies = [0] }
        let routesBefore = MobileProbe.snapshot.routes.count
        let broken = await own.resolvedPlaybackRef(for: stream, permitsUsenetFallbackCreate: true)
        precondition(broken == nil && MobileProbe.snapshot.routes.count == routesBefore + 1)
        MobileProbe.state.withLock { $0.replies = [504, 422, 200] }
        let savedRef = await own.resolvedPlaybackRef(for: stream, episode: .init(season: 1, episode: 3))
        precondition(savedRef?.usenetRoute == .savedNNTP && MobileProbe.snapshot.routes.suffix(3) == ["addon", "saved", "saved"])
        if ProcessInfo.processInfo.arguments.contains("--fixture-history") {
            try await history(http)
            savedRef?.nativeUsenetLease?.close()
            await UsenetNodeClient.OperationLease.settleCancels()
            VortxNativeServer.stop()
            return
        }
        surface.nativePlaybackLease = savedRef?.nativeUsenetLease
        for engine in engines {
            surface.player = engine
            surface.propertyChange(propertyName: "time", data: nil, loadToken: 1)
            surface.propertyChange(propertyName: "eof", data: nil, loadToken: 1)
        }
        precondition(received == 2, "a proposed successor lent authority to an old callback")
        for engine in engines {
            surface.player = engine
            engine.nativeMediaAdmission = UsenetNodeClient.OperationLease.nativeAdmission(
                for: savedRef!.url, lease: savedRef?.nativeUsenetLease)
            surface.propertyChange(propertyName: "time", data: nil, loadToken: 1)
        }
        precondition(received == 4, "an accepted replacement lost its own callbacks")
        delayed.nativePlaybackLease = savedRef?.nativeUsenetLease
        precondition(!delayed.admitsNativeLoad(ref.url, preserving: true),
                     "a pending replacement cannot lend a lease to an old seek")
        precondition(delayed.admitsNativeLoad(savedRef!.url, preserving: false))
        delayed.acceptedPlaybackLease = delayed.nativePlaybackLease
        precondition(delayed.admitsNativeLoad(savedRef!.url, preserving: true))
        av.nextNativeMediaAdmission = UsenetNodeClient.OperationLease.nativeAdmission(for: savedRef!.url,
                                                                                      lease: savedRef?.nativeUsenetLease)
        precondition(av.admitNativeLoad(savedRef!.url))
        av.lastLoadURL = savedRef!.url
        precondition(av.admitNativeLoad(savedRef!.url))
        savedRef?.nativeUsenetLease?.close()
        precondition(!av.admitNativeLoad(savedRef!.url))
        precondition(!delayed.admitsNativeLoad(savedRef!.url, preserving: true))
        await UsenetNodeClient.OperationLease.settleCancels()
        let suite = "test.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let memory = UsenetReleaseMemory(defaults: defaults)
        memory.link(nzbURLs: stream.usenetURLs, postHash: String(repeating: "c", count: 64))
        memory.forgetPendingDiskConfirmation()
        let forget = VortxNativeServer.protectedSession!.captureForget(when: { true })
        let confirmation = OSAllocatedUnfairLock<Bool?>(initialState: nil)
        precondition(forget { confirmed in confirmation.withLock { $0 = confirmed } })
        try await waitFor { confirmation.withLock { $0 == true } }
        precondition(MobileProbe.snapshot.forgotten == 1)
        precondition(memory.knownPostHashes(forNZBURLs: stream.usenetURLs) == [nil])
        precondition(memory.owedEngineForget != nil && UsenetReleaseMemory(defaults: defaults).owedEngineForget == memory.owedEngineForget)
        let lookups = UsenetReleaseLookups(memory: memory, endpoint: { StremioServer.usenetEndpoint?.base },
                                           servers: { fatalError("unowned provider lookup") })
        lookups.ask(nzbURLs: stream.usenetURLs, list: "fixture")
        let providerCapture = CredentialScopeRegistry.shared.capture()
        let encoded = UsenetProviderServerList(servers: [saved]).encoded()!
        precondition(Keychain.set(String(decoding: encoded, as: UTF8.self), for: "fixture") == .success)
        var replacement = saved
        replacement.password = "changed"
        let revised = UsenetProviderServerList(servers: [replacement])
        Keychain.deny(true)
        precondition(!UsenetProviderStore.save(revised, ownerCapture: providerCapture))
        Keychain.deny(false)
        let cloudOnly = FixtureStream(usenetURLs: stream.usenetURLs, usenetServers: [],
                                      fileIdx: nil, fileMustInclude: nil)
        let warm = FixtureWarmGate()
        let preSnapshot = CoordinatorFixture(warmGate: warm)
        let warming = Task { await preSnapshot.resolvedPlaybackRef(for: cloudOnly, permitsProviderCreate: true) }
        while !(await warm.entered) { await Task.yield() }
        precondition(UsenetProviderStore.clear(ownerCapture: providerCapture))
        await warm.release()
        let changedDuringWarm = await warming.value
        let breaker = FixtureWarmGate()
        await ProviderCircuitBreaker.shared.gateAdmission(breaker)
        let dispatch = Task { await coordinator.resolvedPlaybackRef(for: cloudOnly, permitsProviderCreate: true) }
        while !(await breaker.entered) { await Task.yield() }
        precondition(UsenetProviderStore.clear(ownerCapture: providerCapture))
        await breaker.release()
        let changedDuringBreaker = await dispatch.value
        let afterProviderChange = await cloud.calls
        precondition(changedDuringWarm == nil && changedDuringBreaker == nil && afterProviderChange == original,
                     "provider edits cannot authorise a new cloud submission")
        precondition(Keychain.set(String(decoding: encoded, as: UTF8.self), for: "fixture") == .success)
        let beforeBoundary = await attempt()
        UsenetLocalResolver.installAccountBoundaryForget()
        let oldDebt = memory.owedEngineForget
        memory.forgetAtAccountBoundary()
        precondition(beforeBoundary?.nativeUsenetLease?.isClosed == true && !forget { _ in fatalError("stale erase") })
        precondition(memory.owedEngineForget != oldDebt && memory.engineForgetOwed)
        for mode in ["gate", "gateABA", "account", "profile", "picker", "child", "installation", "providers", "clear", "cancel"] {
            MobileProbe.state.withLock { s in
                s.held = ""
                s.pause = mode == "cancel" ? "poll" : "submit"
                if mode == "cancel" { s.replies = [202] }
            }
            let priorRetirements = MobileProbe.snapshot.retires
            let late = Task { await attempt() }
            try await waitFor { !MobileProbe.snapshot.held.isEmpty }
            switch mode {
            case "gate": MobileProbe.setEnabled(false)
            case "gateABA": MobileProbe.setEnabled(false); MobileProbe.setEnabled(true)
            case "account": CredentialScopeRegistry.shared.retire()
            case "profile": LegacyWatchOwnership.epoch.withLock { $0 = UUID() }
            case "picker":
                ProfileStore.shared.needsPicker = true
                ProfileStore.shared.needsPicker = false
            case "child":
                ProfileStore.shared.active?.isKids = true
                ProfileStore.shared.active?.isKids = false
            case "installation": MobileProbe.installed.withLock { $0 = false }
            case "providers":
                precondition(UsenetProviderStore.save(revised, ownerCapture: CredentialScopeRegistry.shared.capture()))
            case "clear":
                precondition(UsenetProviderStore.clear(ownerCapture: CredentialScopeRegistry.shared.capture()))
            default: late.cancel()
            }
            MobileProbe.resume.signal()
            let value = await late.value
            precondition(value == nil)
            let id = MobileProbe.snapshot.operations.last!
            if mode == "providers" || mode == "clear" {
                try await waitFor { MobileProbe.snapshot.cancels.contains(id) || MobileProbe.snapshot.retires > priorRetirements }
            } else {
                try await waitFor { MobileProbe.snapshot.cancels.contains(id) }
            }
            MobileProbe.setEnabled(true)
            MobileProbe.installed.withLock { $0 = true }
        }
        precondition(MobileProbe.snapshot.abandoned == 1)
        let tapA = Task { await attempt() }
        let tapB = Task { await attempt() }
        guard let first = await tapA.value?.nativeUsenetLease, let second = await tapB.value?.nativeUsenetLease else {
            fatalError("concurrent tap")
        }
        precondition(first.id != second.id)
        MobileProbe.state.withLock { $0.dropCancels = 4 }
        let beforeLost = MobileProbe.snapshot.operations
        first.close()
        await UsenetNodeClient.OperationLease.settleCancels()
        let blocked = await attempt()
        precondition(blocked == nil && MobileProbe.snapshot.operations == beforeLost && !second.isClosed)
        let resumed = await attempt()
        precondition(resumed != nil && MobileProbe.snapshot.cancels.suffix(5).allSatisfy { $0 == first.id })
        resumed?.nativeUsenetLease?.close()
        second.close()
        await UsenetNodeClient.OperationLease.settleCancels()
        for i in 0..<100 {
            let current = await attempt()
            guard let oldLease = current?.nativeUsenetLease else { fatalError("missing lease") }
            if i == 0 { MobileProbe.state.withLock { $0.loseStop = true } }
            VortxNativeServer.stopOnBackground()
            precondition(VortxNativeServer.publishedBaseURL == nil && oldLease.isClosed)
            VortxNativeServer.startIfNeeded()
            VortxNativeServer.startIfNeeded()
            try await waitFor { VortxNativeServer.publishedPort == 4123 }
            oldLease.close()
            await UsenetNodeClient.OperationLease.settleCancels()
            precondition(oldLease.isClosed)
        }
        precondition(MobileProbe.snapshot.launches == 101 && MobileProbe.snapshot.stops == 101)
        VortxNativeServer.stopOnBackground()
        try await waitFor { !MobileProbe.snapshot.active }
        MobileProbe.state.withLock { $0.pause = "start"; $0.held = "" }
        VortxNativeServer.startIfNeeded()
        try await waitFor { MobileProbe.snapshot.held == "start" }
        VortxNativeServer.stopOnBackground()
        VortxNativeServer.startIfNeeded()
        MobileProbe.resume.signal()
        try await waitFor { VortxNativeServer.publishedPort == 4123 }
        MobileProbe.state.withLock { $0.pause = "stop"; $0.held = "" }
        VortxNativeServer.stopOnBackground()
        try await waitFor { MobileProbe.snapshot.held == "stop" }
        VortxNativeServer.startIfNeeded()
        precondition(VortxNativeServer.publishedPort == nil)
        MobileProbe.resume.signal()
        try await waitFor { VortxNativeServer.publishedPort == 4123 }
        VortxNativeServer.stopOnBackground()
        try await waitFor { !MobileProbe.snapshot.active }
        try await usageChecks(saved: saved, addon: stream)
        try await backupChecks(saved: saved, addon: stream)
        try await deadlineChecks(saved: saved, addon: stream)
        MobileProbe.state.withLock { $0.linked = false }
        VortxNativeServer.startIfNeeded()
        try await waitFor { VortxNativeServer.statusDescription.contains("unavailable") }
        let refused = await attempt()
        let final = await cloud.calls
        precondition(refused == nil && final == original && StremioServer.usenetEndpoint == nil)
        let badHint = FixtureStream(usenetURLs: stream.usenetURLs, usenetServers: ["invalid"],
                                    fileIdx: nil, fileMustInclude: nil)
        let noMembershipProof = await coordinator.resolveExplicitUsenetPlayback(for: badHint)
        if case .ready = noMembershipProof { fatalError("an omitted protected provider authorised cloud creation") }
        let marked = await coordinator.resolveExplicitUsenetPlayback(for: stream, torBoxCachedUsenetURLs: Set(stream.usenetURLs))
        if case .ready = marked { fatalError("cached label created a paid job after a protected refusal") }
        let cachedPermission = await cloud.lastAllowCreate
        precondition(cachedPermission == false)
        await cloud.setExistingJob(true)
        let reused = await attempt()
        let allowed = await cloud.lastAllowCreate
        precondition(reused?.usenetRoute == .torBoxCloud && allowed == false)
        precondition(FixtureProbeLines.shared.snapshot.allSatisfy {
            !$0.contains("one.invalid") && !$0.contains("two.invalid") && !$0.contains("fixture.invalid")
                && !$0.contains(Fixture.key) && !$0.contains("example")
        })
        print("PASS mobile protected controls, opt-in, admission, selector, cancellation, ownership, 100 FIFO launches, no cloud fallback")
    }
}
