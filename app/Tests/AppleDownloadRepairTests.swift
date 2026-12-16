import Foundation
import Combine
import CryptoKit
import os

extension UsenetProviderStore {
    static func loadEnabledServers(ownerCapture capture: CredentialScopeRegistry.Capture) -> [UsenetProviderServer]? {
        // SwiftUI form is type-checked here. Session probes never read user credentials.
        preconditionFailure("session probe read credentials")
    }
}

enum AppleDownloadRepairTests {
    private final class Fake: Sendable {
        let mode: String
        let events = OSAllocatedUnfairLock(initialState: [String]())
        let live = OSAllocatedUnfairLock(initialState: true)
        let key = String(repeating: "a", count: 32), post = String(repeating: "c", count: 64)
        let movie = Data([0, 0, 0, 0, 102, 116, 121, 112] + Array(repeating: UInt8(3), count: 120))
        var digest: String { SHA256.hash(data: movie).map { String(format: "%02x", $0) }.joined() }
        init(_ mode: String) { self.mode = mode }
        var calls: [String] { events.withLock { $0 } }
        func record(_ event: String) { events.withLock { $0.append(event) } }
        func control(_ input: Data, _ body: Data) -> Data? {
            let request = try! JSONSerialization.jsonObject(with: input) as! [String: Any]
            let op = request["op"] as! String
            record(op)
            func json(_ object: [String: Any]) -> Data { try! JSONSerialization.data(withJSONObject: object) }
            switch op {
            case "startRecovery":
                precondition(Set(request.keys) == ["op", "version", "challenge"] && body.isEmpty)
                return json(["kind": "launched", "port": 0, "version": 1, "runtime": String(repeating: "1", count: 48),
                             "challenge": request["challenge"]!, "capabilities": ["downloadRecovery": mode == "old" ? 2 : 1,
                                  "selectedGapBytes": 1], "operations": ["attach", "stop", "retire", "poll", "cancel",
                                  "submit", "abandon", "remove"]])
            case "attach": return json(["kind": "attached", "owner": String(repeating: "2", count: 16)])
            case "submit":
                if mode == "retired-before-read" { live.withLock { $0 = false } }
                precondition(request["route"] as? String == "saved" && request["requestedBytes"] as? Int == 0 &&
                             request["freeBytes"] == nil)
                let fields = try! JSONSerialization.jsonObject(with: body) as! [String: Any]
                precondition(Set(fields.keys) == ["operationId", "downloadRecovery", "nzbUrl", "servers", "segmentHealth", "fileIdx"])
                precondition(fields["downloadRecovery"] as? Int == 1 && fields["fileIdx"] as? Int == 3)
                var reply: [String: Any] = ["key": key, "postHash": mode == "post" ? "wrong" : post,
                    "segmentHealth": ["missingParts": mode == "healthy" ? 0 : 1], "selectedGapBytes": mode == "oversize" ? 128 : 4]
                if mode == "no-gap" { reply["selectedGapBytes"] = nil }
                if mode == "fraction" { reply["selectedGapBytes"] = 4.5 }
                return json(["kind": "reply", "status": 200, "body": reply])
            case "remove": return json(["kind": mode == "remove" ? "unknown" : "removed"])
            case "cancel": return json(["kind": "cancelled"])
            case "retire": return json(["kind": "retired"])
            case "stop":
                let failed = mode == "stop" || (mode == "retry" && calls.filter { $0 == "stop" }.count <= 2)
                return json(["kind": failed ? "unknown" : "stopped"])
            default: preconditionFailure("unexpected operation")
            }
        }

        func repair(_ data: Data, _ original: Data, _ parity: Data) -> Data? {
            record("solve")
            let fields = try! JSONSerialization.jsonObject(with: data) as! [String: Any]
            precondition(Set(fields.keys) == ["version", "runtime", "owner", "operationId", "key", "postHash",
                                             "sha256", "requestedBytes", "freeBytes"])
            precondition(fields["sha256"] as? String == digest && fields["postHash"] as? String == post)
            precondition(original.count == movie.count && parity.count == 64)
            if mode == "revoked" { live.withLock { $0 = false } }
            return mode == "corrupt" ? original : movie
        }
    }

    @MainActor
    static func sessionChecks() async {
        let access = UsenetRepairAccess.shared
        let fake = Fake("success")
        let service = UsenetDownloadRepair {
            ProtectedNzbControl(recovery: fake.repair, call: fake.control)
        }
        let credentials = CredentialScopeRegistry.shared.capture()
        func enable() async {
            guard let candidate = access.begin(credentials) else { return }
            await access.enable(candidate, service: service)
        }
        MobileProbe.setEnabled(false)
        await enable()
        precondition(access.grant == nil && fake.calls.isEmpty)
        MobileProbe.setEnabled(true)
        if ProcessInfo.processInfo.arguments.contains("-stremiox-no-server") {
            await enable()
            precondition(access.grant == nil && fake.calls.isEmpty, "server disable must suppress repair")
            return
        }
        let protectedGate = RemoteConfig.protectedUsenetGate
        RemoteConfig.repair.withLock { $0 = nil }
        await enable()
        precondition(access.grant == nil && fake.calls.isEmpty && !access.mayExplain(credentials),
                     "the repair switch suppresses even the readiness check")
        RemoteConfig.repair.withLock { $0 = UUID() }
        precondition(protectedGate != nil && RemoteConfig.protectedUsenetGate == protectedGate)
        let profiles = ProfileStore.shared
        profiles.active?.isKids = true
        await enable()
        precondition(access.grant == nil && fake.calls.isEmpty && !access.mayExplain(credentials))
        profiles.active?.isKids = false
        precondition(access.mayExplain(credentials))
        precondition(UsenetDownloadRepair.maximum == 8 * 1024 * 1024)
        for term in ["raw MP4 or MKV", "original length", "Archive entries cannot", "verified start", "missing parts",
                     "matching PAR2", "SHA-256", "Each local file", "8 MiB"] {
            precondition(UsenetDownloadRepair.requirements.contains(term), "missing recovery limit " + term)
        }
        precondition(UsenetRepairAccess.protectedNote.contains("unavailable while protected playback is active"))
        let primary = UsenetProviderServer(name: "Test", host: "news.example", port: 563, username: "user",
                                          password: "fixture", maxConnections: 1, useSSL: true)
        let eligible = UsenetRepairAccess.eligibleServers
        precondition(eligible([primary]) == [primary.nntpServerURL] && eligible([]) == nil)
        for host in ["localprovider", "local.invalid.local", "192.168.1.25", "127.0.0.1"] {
            var local = primary
            local.host = host
            precondition(local.canConnect && eligible([local]) == nil && eligible([primary, local]) == nil)
            local.enabled = false
            precondition(eligible([primary, local]) == [primary.nntpServerURL])
        }
        var invalid = primary
        invalid.usage = .backup
        precondition(eligible([primary, invalid]) == nil)
        invalid = primary
        invalid.password = String(repeating: "a", count: 1025)
        precondition(invalid.canConnect && eligible([invalid]) == nil)
        invalid = primary
        invalid.useSSL = false
        precondition(eligible([invalid]) == nil)
        precondition(eligible(Array(repeating: primary, count: UsenetNodeClient.providerLimit + 1)) == nil)
        print("PASS shared repair eligibility rejects unsupported addresses, invalid roles and unusable logins")
        profiles.pickedThisLaunch = false
        guard let stale = access.begin(credentials) else { preconditionFailure("missing candidate") }
        profiles.needsPicker = true
        profiles.needsPicker = false
        await access.enable(stale, service: service)
        precondition(access.grant == nil && fake.calls.isEmpty, "the viewer changed before the probe started")
        profiles.pickedThisLaunch = false
        guard let single = UsenetViewerFence.capture() else { preconditionFailure("missing single viewer") }
        profiles.profiles.append(.init())
        profiles.profiles.removeLast()
        precondition(!single(), "a newly required picker retires the original operation")
        profiles.pickedThisLaunch = true
        var owner = UserProfile()
        owner.isOwner = true
        profiles.profiles.append(owner)
        for change in ["ownerOverride", "ownerLegacy", "activeOverride"] {
            await enable()
            guard let grant = access.grant, grant.current() else { preconditionFailure("missing shared grant") }
            switch change {
            case "ownerOverride":
                profiles.profiles[1].addonPreferences?.disabledAddonURLsOverride = ["fixture"]
                profiles.profiles[1].addonPreferences?.disabledAddonURLsOverride = nil
            case "ownerLegacy":
                profiles.profiles[1].disabledAddons = ["fixture"]
                profiles.profiles[1].disabledAddons = nil
            default:
                profiles.profiles[0].addonPreferences?.disabledAddonURLsOverride = ["fixture"]
                profiles.profiles[0].addonPreferences?.disabledAddonURLsOverride = nil
            }
            precondition(!grant.current() && !access.accepts(grant), "stale source visibility after " + change)
        }
        profiles.profiles[0].addonPreferences?.disabledAddonURLsOverride = []
        await enable()
        guard let explicit = access.grant else { preconditionFailure("missing personal grant") }
        profiles.profiles[1].addonPreferences?.disabledAddonURLsOverride = ["fixture"]
        precondition(explicit.current(), "an explicitly empty override does not inherit the owner list")
        profiles.profiles[0].addonPreferences?.disabledAddonURLsOverride = nil
        precondition(!explicit.current(), "resuming inheritance hid a source")
        profiles.profiles.removeLast()
        for change in ["picker", "child", "disabledAddon", "disable", "switch", "providers", "gate", "repair", "credential"] {
            await enable()
            guard let grant = access.grant else { preconditionFailure("missing grant") }
            precondition(access.accepts(grant) && grant.current())
            switch change {
            case "picker":
                profiles.needsPicker = true
                profiles.needsPicker = false
            case "child":
                profiles.active?.isKids = true
                profiles.active?.isKids = false
            case "disabledAddon":
                profiles.active?.disabledAddons = ["fixture"]
                profiles.active?.disabledAddons = nil
            case "disable": access.disable()
            case "switch": LegacyWatchOwnership.epoch.withLock { $0 = UUID() }
            case "providers": UsenetLocalResolver.providersChanged()
            case "gate": MobileProbe.setEnabled(false); MobileProbe.setEnabled(true)
            case "repair":
                RemoteConfig.repair.withLock { $0 = nil }
                RemoteConfig.repair.withLock { $0 = UUID() }
            default: CredentialScopeRegistry.shared.retire()
            }
            precondition(!grant.current() && !access.accepts(grant), "retired grant revived by " + change)
        }
        precondition(!fake.calls.contains("submit"))
        access.disable()
    }

    @MainActor
    static func selectionChecks() async {
        let epoch = CurrentValueSubject<Int, Never>(1)
        let installed = CurrentValueSubject<Bool, Never>(true)
        let ticket = OSAllocatedUnfairLock(initialState: UUID())
        let repaired = UsenetDownloadRepair.Verified(data: Data([1, 2, 3]), container: "mp4")
        func capture() -> ProtectedNzbControl.Current? {
            let selected = ticket.withLock { $0 }
            return UsenetViewerFence.captureSource(epoch: 1, events: epoch.eraseToAnyPublisher(),
                installed: installed.eraseToAnyPublisher(), selection: { ticket.withLock { $0 == selected } })
        }
        installed.send(false)
        precondition(capture() == nil, "a missing or ambiguous installation is not eligible")
        installed.send(true)
        for change in ["source", "uninstall", "selection"] {
            guard let selected = capture() else { preconditionFailure("missing selection") }
            let document = UsenetRepairedCopy(repaired, current: selected)
            precondition((try? document.verifiedWrapper())?.regularFileContents == repaired.data)
            switch change {
            case "source":
                epoch.send(2)
                epoch.send(1)
            case "uninstall":
                installed.send(false)
                installed.send(true)
            default: ticket.withLock { $0 = UUID() }
            }
            let retired = await Task.detached { !selected() }.value
            precondition(retired && (try? document.verifiedWrapper()) == nil, "stale export after " + change)
        }
    }

    #if os(macOS)
    // Exercise the child control route without a listener or a provider.
    private final class Child: URLProtocol, @unchecked Sendable {
        static let creates = OSAllocatedUnfairLock(initialState: 0)
        static let acknowledge = OSAllocatedUnfairLock(initialState: true)
        static let proof = OSAllocatedUnfairLock(initialState: "valid")
        static let waited = OSAllocatedUnfairLock(initialState: false)
        static let delayed = OSAllocatedUnfairLock(initialState: false)
        static let resume = DispatchSemaphore(value: 0)
        static let beforeReply = OSAllocatedUnfairLock<(@Sendable (String) -> Void)?>(initialState: nil)
        static let failedStep = OSAllocatedUnfairLock<String?>(initialState: nil)
        static let holdCreate = OSAllocatedUnfairLock(initialState: false)
        static let pendingCreate = OSAllocatedUnfairLock<Child?>(initialState: nil)
        static let cancels = OSAllocatedUnfairLock(initialState: 0)
        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func stopLoading() {}
        override func startLoading() {
            if request.url?.lastPathComponent == "create", Self.holdCreate.withLock({ $0 }) {
                Self.pendingCreate.withLock { $0 = self }
                return
            }
            deliver()
        }
        func deliver() {
            let url = request.url!
            let status: Int, data: Data
            var headers = [String: String]()
            switch url.lastPathComponent {
            case "capabilities":
                status = 200
                data = Data(#"{"version":1,"raw":true,"multipartYenc":true,"checksumsRequired":true,"operationCancellation":true,"operationIdFormat":"uuid","archives":["rar4-store","rar5-store","7z-copy"],"selection":{"fileIdx":true,"fileMustInclude":true,"episode":true,"fileIdxOrder":"nzb-media-or-archive-entry-order","regexSyntax":"bare-or-js-ims"}}"#.utf8)
            case "create":
                Self.creates.withLock { $0 += 1 }
                status = 200
                data = Data(#"{"key":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}"#.utf8)
            case "cancel":
                Self.cancels.withLock { $0 += 1 }
                let operation = url.deletingLastPathComponent().lastPathComponent
                if request.value(forHTTPHeaderField: "VortX-Wait-For-Drain") == "1" {
                    Self.waited.withLock { $0 = true }
                    switch Self.proof.withLock({ $0 }) {
                    case "valid": headers["VortX-Operation-Drained"] = operation.uppercased()
                    case "other": headers["VortX-Operation-Drained"] = UUID().uuidString
                    case "extra": headers["VortX-Operation-Drained"] = operation + ",extra"
                    default: break
                    }
                }
                if Self.delayed.withLock({ $0 }) {
                    precondition(Self.resume.wait(timeout: .now() + 10) == .success)
                }
                status = Self.acknowledge.withLock { $0 } ? 204 : 500
                data = Data()
            default: preconditionFailure("unexpected child operation")
            }
            Self.beforeReply.withLock { $0 }?(url.lastPathComponent)
            let fail = Self.failedStep.withLock { $0 == url.lastPathComponent }
            if fail && url.lastPathComponent == "create" {
                client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
                return
            }
            let response = HTTPURLResponse(url: url, statusCode: fail ? 503 : status, httpVersion: nil, headerFields: headers)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        }
    }

    private static func admissionChecks() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [Child.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let login = "nntps://login:x@news.invalid:563/1"
        let alias = "nntps://%6Cogin:changed@NEWS.invalid.:443/6"
        let other = "nntps://other:x@news.invalid:563/1"
        let gate = NativeTransportPolicy.MacAdmission.shared
        let original = Process(), replacement = Process()
        gate.childStarted(original)
        func child(_ servers: [String]) async throws -> UsenetNodeClient.OperationLease {
            let stream = try await UsenetNodeClient.createStream(
                base: "http://127.0.0.1:11470", nzbURLs: ["https://index.invalid/nzb"],
                servers: servers, session: session, timeout: 3, ownerIsCurrent: { true })
            return stream.lease!
        }
        @Sendable func attempt(_ servers: [String], _ fake: Fake = Fake("healthy"),
                               read: @escaping UsenetDownloadRepair.Reader = { _, _ in nil }) async -> [String] {
            let recovery = UsenetDownloadRepair { ProtectedNzbControl(recovery: fake.repair, call: fake.control) }
            _ = await recovery.repair(link: "https://index.invalid/file", servers: servers,
                                      selection: .init(fileIdx: 3), digest: fake.digest, read: read,
                                      disk: { (nil, 4000) }, current: { true })
            return fake.calls
        }
        let first = try await child([login])
        let second = try await child([alias])
        let overlapping = await attempt([other, login])
        precondition(overlapping.isEmpty, "repair started in a second process for an active child login")
        let independent = await attempt([other])
        precondition(independent.contains("submit"))
        first.close()
        await UsenetNodeClient.OperationLease.settleCancels()
        let stillHeld = await attempt([login])
        precondition(stillHeld.isEmpty, "same login with another password, limit, host spelling or port escaped")
        Child.delayed.withLock { $0 = true }
        second.close()
        let duringCleanup = await attempt([login])
        precondition(duringCleanup.isEmpty, "closing a stream released its account before child retirement")
        Child.resume.signal()
        await UsenetNodeClient.OperationLease.settleCancels()
        Child.delayed.withLock { $0 = false }
        let free = await attempt([alias])
        precondition(free.contains("submit"))
        for invalid in ["missing", "other", "extra"] {
            let server = "nntps://\(invalid):x@news.invalid:563/1"
            let lease = try await child([server])
            Child.proof.withLock { $0 = invalid }
            lease.close()
            await UsenetNodeClient.OperationLease.settleCancels()
            let unsafe = await attempt([server])
            precondition(unsafe.isEmpty, "an unproven 204 released an account before socket drain")
        }
        precondition(Child.waited.withLock { $0 })
        Child.proof.withLock { $0 = "valid" }
        let late = gate.begin(.child, servers: [login], publication: gate.publication)!
        gate.childExited(original)
        gate.childStarted(replacement)
        precondition(gate.repairConflict(["nntps://missing:x@news.invalid:563/1"]) == nil)
        gate.end(late, drained: true)
        gate.createFinished(late)
        gate.childExited(original)
        precondition(gate.repairConflict([alias]) == .awaitingExit,
                     "stale proof or exit from an earlier child cannot clear a reused port")
        gate.childExited(replacement)
        precondition(gate.repairConflict([alias]) == nil)
        let orphan = try? await child([login])
        precondition(orphan == nil, "a stale endpoint acquired a ticket with no published child")
        gate.childStarted(replacement)

        let busy = Fake("success")
        let resume = DispatchSemaphore(value: 0)
        let task = Task.detached {
            await attempt([login], busy) { _, _ in
                busy.record("reading")
                precondition(resume.wait(timeout: .now() + 10) == .success)
                return nil
            }
        }
        let timeout = ContinuousClock.now.advanced(by: .seconds(5))
        while !busy.calls.contains("reading") && .now < timeout { try await Task.sleep(for: .milliseconds(5)) }
        precondition(busy.calls.contains("reading"))
        let count = Child.creates.withLock { $0 }
        let refused = try? await child([other, alias])
        precondition(refused == nil && Child.creates.withLock { $0 } == count, "child created before repair stopped")
        let unrelated = try await child([other])
        unrelated.close()
        resume.signal()
        _ = await task.value
        await UsenetNodeClient.OperationLease.settleCancels()
        let again = try await child([login])
        Child.acknowledge.withLock { $0 = false }
        again.close()
        await UsenetNodeClient.OperationLease.settleCancels()
        Child.acknowledge.withLock { $0 = true }
        let unconfirmed = await attempt([login])
        precondition(unconfirmed.isEmpty, "lost cancellation acknowledgement freed an active login")
        precondition(gate.repairConflict([alias]) == .awaitingExit)
        let retry = Fake("retry")
        let service = UsenetDownloadRepair { ProtectedNzbControl(recovery: retry.repair, call: retry.control) }
        _ = await service.repair(link: "https://index.invalid/file", servers: [other],
                                 selection: .init(fileIdx: 3), digest: retry.digest, read: { _, _ in nil },
                                 disk: { (nil, 4000) }, current: { true })
        precondition(retry.calls.filter { $0 == "stop" }.count == 2)
        let blocked = try? await child([other])
        precondition(blocked == nil, "unknown repair stop freed an active login")
        let available = await service.available(current: { true })
        precondition(available)
        let restored = try await child([other])
        restored.close()
        await UsenetNodeClient.OperationLease.settleCancels()
        gate.childExited(replacement)
        let withdrawn = Process()
        let published = OSAllocatedUnfairLock(initialState: true)
        gate.childStarted(withdrawn) { published.withLock { $0 } }
        let admitted = try await child([login])
        let retained = UsenetNodeClient.Endpoint(base: "http://127.0.0.1:11470")
        let before = Child.creates.withLock { $0 }
        Child.beforeReply.withLock { hook in
            hook = { method in if method == "create" { published.withLock { $0 = false } } }
        }
        let pending = try? await child([login])
        Child.beforeReply.withLock { $0 = nil }
        precondition(pending == nil && admitted.isClosed,
                     "withdrawing the endpoint before child exit left a stream usable")
        let queued = try? await UsenetNodeClient.createStream(
            endpoint: retained, nzbURLs: ["https://index.invalid/nzb"], servers: [login],
            session: session, timeout: 3, ownerIsCurrent: { true })
        precondition(queued == nil && Child.creates.withLock { $0 } == before + 1)
        admitted.close()
        await UsenetNodeClient.OperationLease.settleCancels()
        precondition(gate.repairConflict([login]) == .awaitingExit)
        gate.childExited(withdrawn)
        precondition(gate.repairConflict([login]) == nil)
        for held in ["create", "capabilities"] {
            let old = Process(), new = Process()
            gate.childStarted(old)
            let accepted = Child.creates.withLock { $0 }
            Child.beforeReply.withLock { hook in
                hook = { method in
                    if method == held {
                        gate.childExited(old)
                        gate.childStarted(new)
                    }
                }
            }
            let stale = try? await child([login])
            Child.beforeReply.withLock { $0 = nil }
            precondition(stale == nil, "a late \(held) reply crossed a same-port server restart")
            precondition(Child.creates.withLock { $0 } == accepted + (held == "create" ? 1 : 0))
            await UsenetNodeClient.OperationLease.settleCancels()
            gate.childExited(new)
        }
        let old = Process(), new = Process()
        gate.childStarted(old)
        let oldEndpoint = UsenetNodeClient.Endpoint(base: "http://127.0.0.1:11470")
        let mounted = try await child([login])
        let media = URL(string: "http://127.0.0.1:11470/nzb/stream?key=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa")!
        let wrong = URL(string: "http://127.0.0.1:11470/nzb/stream?key=other")!
        let read = UsenetNodeClient.OperationLease.nativeAdmission(for: media, lease: mounted)
        precondition(read?() == true)
        precondition(!UsenetNodeClient.OperationLease.admitsMedia(media, lease: nil))
        precondition(!UsenetNodeClient.OperationLease.admitsMedia(wrong, lease: mounted))
        gate.childExited(old)
        gate.childStarted(new)
        precondition(mounted.isClosed && read?() == false)
        precondition(!UsenetNodeClient.PlaybackSource.incoming(mounted).admits(media, mounted: nil))
        let accepted = Child.creates.withLock { $0 }
        let staleStart = try? await UsenetNodeClient.createStream(
            endpoint: oldEndpoint, nzbURLs: ["https://index.invalid/nzb"], servers: [login],
            session: session, timeout: 3, ownerIsCurrent: { true })
        precondition(staleStart == nil && Child.creates.withLock { $0 } == accepted,
                     "a retained endpoint launched on a replacement child")
        do {
            try await mounted.validateOwner()
            preconditionFailure("retired Mac lease still validates")
        } catch is CancellationError {}
        await UsenetNodeClient.OperationLease.settleCancels()
        precondition(gate.repairConflict([login]) == nil,
                     "a bound stream from a verified dead child required a second restart")
        gate.childExited(new)
        for step in ["capabilities", "create"] {
            let old = Process(), replacement = Process()
            gate.childStarted(old)
            Child.failedStep.withLock { $0 = step }
            Child.beforeReply.withLock { hook in
                hook = { method in
                    if method == step {
                        gate.childExited(old)
                        gate.childStarted(replacement)
                    }
                }
            }
            do {
                _ = try await UsenetNodeClient.createStream(
                    channel: .legacy(.init(base: "http://127.0.0.1:11470")), addon: true,
                    nzbURLs: ["https://index.invalid/nzb"], servers: [login], session: session,
                    timeout: 3, selection: .init(), onRelease: { _ in },
                    segmentHealth: .init(enabled: { false }, warn: { _ in }), ownerIsCurrent: { true })
                preconditionFailure("retired process returned a stream")
            } catch is CancellationError {
            } catch { preconditionFailure("retired process failure became a new route attempt") }
            Child.failedStep.withLock { $0 = nil }
            Child.beforeReply.withLock { $0 = nil }
            await UsenetNodeClient.OperationLease.settleCancels()
            gate.childExited(replacement)
        }
        for mode in ["replace", "between", "same"] {
            let old = Process(), replacement = Process()
            gate.childStarted(old)
            let viewer = OSAllocatedUnfairLock(initialState: true)
            let prior = Child.cancels.withLock { $0 }
            Child.holdCreate.withLock { $0 = true }
            let start = Task.detached {
                try await UsenetNodeClient.createStream(
                    endpoint: .init(base: "http://127.0.0.1:11470"), nzbURLs: ["https://index.invalid/nzb"],
                    servers: [login], session: session, timeout: 8, ownerIsCurrent: { viewer.withLock { $0 } })
            }
            let deadline = ContinuousClock.now.advanced(by: .seconds(5))
            while Child.pendingCreate.withLock({ $0 == nil }) && .now < deadline {
                try await Task.sleep(for: .milliseconds(5))
            }
            guard let held = Child.pendingCreate.withLock({ let held = $0; $0 = nil; return held }) else {
                preconditionFailure("create was not held before dispatch")
            }
            Child.holdCreate.withLock { $0 = false }
            if mode == "between" { gate.childExited(old) }
            viewer.withLock { $0 = false }
            if mode == "between" {
                UsenetNodeClient.OperationLease.retireAll()
            } else {
                while Child.cancels.withLock({ $0 == prior }) && .now < deadline {
                    try await Task.sleep(for: .milliseconds(5))
                }
                precondition(Child.cancels.withLock { $0 } == prior + 1, "owner loss did not cancel promptly")
            }
            await UsenetNodeClient.OperationLease.settleCancels()
            let pendingConflict = gate.repairConflict([alias])
            if mode == "replace" { gate.childExited(old) }
            if mode != "same" { gate.childStarted(replacement) }
            let during = await attempt([login])
            held.deliver()
            do {
                _ = try await start.value
                preconditionFailure("late create crossed viewer retirement")
            } catch is CancellationError {}
            await UsenetNodeClient.OperationLease.settleCancels()
            let after = await attempt([login])
            precondition(mode == "same" ? after.contains("submit") : after.isEmpty,
                         "old child cancellation cleared a queued create on a replacement")
            precondition(pendingConflict == .inUse && during.isEmpty,
                         "a queued request lost its quota before the request completed")
            gate.childExited(mode == "same" ? old : replacement)
            precondition(gate.repairConflict([alias]) == nil)
        }
        print("PASS owner cancellation stays prompt while Mac repair waits for create and cleanup across restart")
        print("PASS withdrawal cancels starts, reads and stale errors, verified exits retire bound streams")
        print("PASS Mac child replacement blocks late capabilities, creates, action and mounted reads")
        print("PASS Mac child and repair exclusion by provider login, partial overlap, both start orders and uncertain stops")
    }
    #endif

    static func run() async throws {
        await sessionChecks()
        if ProcessInfo.processInfo.arguments.contains("-stremiox-no-server") {
            print("PASS server disable prevents any local repair probe")
            return
        }
        await selectionChecks()
        #if os(macOS)
        try await admissionChecks()
        #endif
        precondition(!UsenetDownloadRepair.validSelection(.init()))
        precondition(!UsenetDownloadRepair.validSelection(.init(fileIdx: -1)))
        precondition(!UsenetDownloadRepair.validSelection(.init(fileMustInclude: "  ")))
        precondition(!UsenetDownloadRepair.validSelection(.init(episode: .init(season: 1, episode: 0))))
        precondition(UsenetDownloadRepair.validSelection(.init(fileIdx: 0)))
        precondition(UsenetDownloadRepair.validSelection(.init(episode: .init(season: 0, episode: 1))))
        let root = URL(fileURLWithPath: ProcessInfo.processInfo.environment["VORTX_TEST_NATIVE_CACHES"]!)
        let sample = root.appendingPathComponent("original")
        let alias = root.appendingPathComponent("alias")
        let bytes = Data(repeating: 7, count: 64)
        try bytes.write(to: sample)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: sample)
        precondition(UsenetDownloadRepair.readLocal(sample) { $0 == 64 } == bytes)
        precondition(UsenetDownloadRepair.readLocal(sample) { _ in false } == nil)
        precondition(UsenetDownloadRepair.readLocal(alias) { _ in true } == nil)
        precondition(UsenetDownloadRepair.readLocal(root) { _ in true } == nil)
        let nonlocal = URL(string: "https://fixture.invalid/document")!
        precondition(UsenetDownloadRepair.readLocal(nonlocal) { _ in true } == nil)
        try FileManager.default.removeItem(at: alias)
        try FileManager.default.removeItem(at: sample)
        for mode in ["old", "no-gap", "fraction", "oversize", "post", "healthy", "healthy-file", "read-failure",
                     "full", "bad-parity", "revoked", "corrupt", "retired-before-read", "retired-before-parity",
                     "remove", "stop", "success"] {
            let fake = Fake(mode)
            let recovery = UsenetDownloadRepair {
                ProtectedNzbControl(recovery: fake.repair, call: fake.control)
            }
            let result = await recovery.repair(
                link: "https://index.invalid/file", servers: ["nntps://u:p@news.invalid:563/2"],
                selection: .init(fileIdx: 3), digest: fake.digest,
                read: { parity, accepts in
                    guard accepts(parity ? 64 : 128) else { return nil }
                    fake.record(parity ? "parity" : "original")
                    if parity {
                        return mode == "bad-parity" ? Data(count: 64) : Data("PAR2\0PKT".utf8) + Data(count: 56)
                    }
                    if mode == "retired-before-parity" { fake.live.withLock { $0 = false } }
                    if mode == "read-failure" { return nil }
                    return mode == "healthy-file" ? fake.movie : Data(count: 128)
                }, disk: { (nil, mode == "full" ? 32 : 4000) }, current: { fake.live.withLock { $0 } })
            precondition((result != nil) == (mode == "success"), "incorrect result for \(mode)")
            if let result { precondition(result.data == fake.movie && result.container == "mp4") }
            if ["old", "no-gap", "fraction", "oversize", "post", "healthy", "full", "retired-before-read"].contains(mode) {
                precondition(!fake.calls.contains("original"), "early read for \(mode)")
            }
            if ["healthy-file", "read-failure", "retired-before-parity"].contains(mode) {
                precondition(!fake.calls.contains("parity") && !fake.calls.contains("solve"))
            }
            if fake.calls.contains("startRecovery") { precondition(fake.calls.contains("stop")) }
            if fake.calls.contains("submit") { precondition(fake.calls.contains("retire")) }
            if mode == "success" {
                precondition(fake.calls == ["startRecovery", "attach", "submit", "original", "parity",
                                             "solve", "remove", "retire", "stop"])
            }
        }
        print("PASS Apple local recovery, strict capability, selected damage, viewer and source retirement, lazy documents, export and verified teardown")
    }
}
