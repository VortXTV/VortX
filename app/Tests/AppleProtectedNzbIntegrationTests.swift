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
        var routes: [String] = [], operations: [String] = [], cancels: [String] = []
        var replies: [Int] = []
        var linked = true, loseStop = false, held = "", active = false
        var pause = "", abandoned = 0, dropCancels = 0
    }
    static let enabled = OSAllocatedUnfairLock(initialState: false)
    static let gate = OSAllocatedUnfairLock(initialState: UUID())
    static func setEnabled(_ value: Bool) {
        enabled.withLock { $0 = value }
        gate.withLock { $0 = UUID() }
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
                return abi.answer(json(input), body)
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
            if op == "forgetMemory" { state.withLock { $0.forgotten += 1 } }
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
                let first = snapshot.routes.count
                if first < 2 {
                    precondition((payload["fileIdx"] != nil) == (first == 0))
                    precondition((payload["episode"] != nil) == (first == 0))
                    precondition(payload["fileMustInclude"] as? String == "sample")
                }
                precondition(input["freeBytes"] != nil && payload["freeBytes"] == nil && payload["route"] == nil)
                let route = input["route"] as! String
                let id = payload["operationId"] as! String
                precondition(submitted.withLock { $0.insert(id).inserted })
                let status = state.withLock { s in
                    s.routes.append(route)
                    s.operations.append(id)
                    return s.replies.isEmpty ? 200 : s.replies.removeFirst()
                }
                if status == 0 { return nil }
                if status == 202 { return json(["kind": "pending", "ticket": Fixture.ticket]) }
                if status == 200 {
                    return json(["kind": "reply", "status": 200, "body": ["key": Fixture.key]])
                }
                return json(["kind": "reply", "status": status,
                             "body": ["error": status == 422 ? "selection_unmatched" : "provider_timeout"]])
            }
            return abi.answer(data, body)
        }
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

    static func main() async throws {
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
        precondition(forget())
        try await waitFor { MobileProbe.snapshot.forgotten == 1 }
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
        precondition(beforeBoundary?.nativeUsenetLease?.isClosed == true && !forget())
        precondition(memory.owedEngineForget != oldDebt && memory.engineForgetOwed)
        for mode in ["gate", "gateABA", "account", "profile", "installation", "providers", "clear", "cancel"] {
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
