import Foundation
import Combine
import CryptoKit
import Darwin
import os

extension UsenetProviderStore {
    static func loadEnabledServers(ownerCapture capture: CredentialScopeRegistry.Capture) -> [UsenetProviderServer]? {
        // SwiftUI form is type-checked here. Session probes never read user credentials.
        preconditionFailure("session probe read credentials")
    }
}

enum AppleDownloadRepairTests {
    @TaskLocal private static var exporting = false

    private final class Fake: Sendable {
        let mode: String
        let events = OSAllocatedUnfairLock(initialState: [String]())
        let live = OSAllocatedUnfairLock(initialState: true)
        let operation = OSAllocatedUnfairLock(initialState: "")
        let descriptorLaunch = OSAllocatedUnfairLock(initialState: false)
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
                let files = request["downloadRecovery"] as? Int == 2
                let keys = files ? ["op", "version", "challenge", "downloadRecovery"] : ["op", "version", "challenge"]
                precondition(Set(request.keys) == Set(keys) && request["version"] as? Int == 1 && body.isEmpty)
                descriptorLaunch.withLock { $0 = files }
                if mode == "refused" { return nil }
                let capability = mode == "old" ? 2 : (mode == "legacy-echo" || !files ? 1 : 2)
                return json(["kind": "launched", "port": 0, "version": 1, "runtime": String(repeating: "1", count: 48),
                             "challenge": request["challenge"]!, "capabilities": ["downloadRecovery": capability,
                                  "selectedGapBytes": 1], "operations": ["attach", "stop", "retire", "poll", "cancel",
                                  "submit", "abandon", "remove"]])
            case "attach": return json(["kind": "attached", "owner": String(repeating: "2", count: 16)])
            case "submit":
                if mode == "retired-before-read" { live.withLock { $0 = false } }
                precondition(request["route"] as? String == "saved" && request["requestedBytes"] as? Int == 0 &&
                             request["freeBytes"] == nil)
                let fields = try! JSONSerialization.jsonObject(with: body) as! [String: Any]
                precondition(Set(fields.keys) == ["operationId", "downloadRecovery", "nzbUrl", "servers", "segmentHealth", "fileIdx"])
                let version = descriptorLaunch.withLock { $0 ? 2 : 1 }
                precondition(request["downloadRecovery"] == nil && fields["downloadRecovery"] as? Int == version
                             && fields["fileIdx"] as? Int == 3)
                let submittedID = fields["operationId"] as! String
                operation.withLock { $0 = submittedID }
                var reply: [String: Any] = ["key": key, "postHash": mode == "post" ? "wrong" : post,
                    "segmentHealth": ["missingParts": mode == "healthy" ? 0 : 1], "selectedGapBytes": mode == "oversize" ? 128 : 4]
                if mode == "large" { reply["selectedGapBytes"] = UsenetDownloadRepair.maximum + 1 }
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
        for mode in ["files-probe", "volumes-probe", "legacy-echo"] {
            let probe = Fake(mode)
            let volumes: ProtectedNzbControl.RecoverVolumes = { _, _, _, _ in
                preconditionFailure("a launch probe must not open volumes")
            }
            let files = UsenetDownloadRepair {
                ProtectedNzbControl(recovery: probe.repair, descriptors: { _, _, _, _ in
                    preconditionFailure("a launch probe must not open files")
                }, volumes: mode == "files-probe" ? nil : volumes, call: probe.control)
            }
            guard let candidate = access.begin(credentials) else { preconditionFailure("missing file grant") }
            await access.enable(candidate, service: files)
            precondition(probe.descriptorLaunch.withLock { $0 } && !probe.calls.contains("submit"))
            if mode == "legacy-echo" { precondition(access.grant == nil && probe.calls == ["startRecovery", "stop"]) }
            else {
                precondition(access.grant?.descriptors == true && access.grant?.volumes == (mode == "volumes-probe"))
            }
        }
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

    private static func largeFileCheck(in folder: URL) async throws {
        let original = folder.appendingPathComponent("sample.mkv")
        let parity = folder.appendingPathComponent("sample.par2")
        let length = Int64(UsenetDownloadRepair.maximum + 64)
        let header = Data([0x1a, 0x45, 0xdf, 0xa3])
        func sparse(_ url: URL, _ prefix: Data) throws {
            try prefix.write(to: url)
            precondition(chmod(url.path, 0o600) == 0)
            let handle = try FileHandle(forWritingTo: url)
            defer { try? handle.close() }
            try handle.truncate(atOffset: UInt64(length))
            try handle.seek(toOffset: UInt64(length - 1))
            try handle.write(contentsOf: Data([1]))
        }
        try sparse(original, header)
        try sparse(parity, Data("PAR2\0PKT".utf8))
        var hash = SHA256()
        hash.update(data: header)
        let block = Data(count: 64 * 1024)
        var remaining = Int(length) - header.count
        while remaining > 0 {
            let size = min(remaining, block.count)
            hash.update(data: block.prefix(size))
            remaining -= size
        }
        let digest = hash.finalize().map { String(format: "%02x", $0) }.joined()
        let fake = Fake("large")
        let recovery = UsenetDownloadRepair {
            ProtectedNzbControl(recovery: fake.repair, descriptors: { data, _, _, output in
                fake.record("files")
                let fields = try! JSONSerialization.jsonObject(with: data) as! [String: Any]
                precondition(fields["requestedBytes"] as? Int64 == length && fields["freeBytes"] as? Int64 == 2 * length)
                precondition(fields["sha256"] as? String == digest && ftruncate(output, length) == 0)
                return header.withUnsafeBytes { pwrite(output, $0.baseAddress!, $0.count, 0) == $0.count ? 1 : 0 }
            }, call: fake.control)
        }
        let result = await recovery.repairFiles(
            link: "https://index.invalid/file", servers: ["nntps://recovery.invalid:563/1"], selection: .init(fileIdx: 3),
            digest: digest, original: original, parity: parity, descriptors: true, scratch: folder,
            disk: { (nil, 2 * length) }, current: { true })
        guard case .file(let copy)? = result else { preconditionFailure("lost repair above the legacy byte limit") }
        precondition(fake.calls == ["startRecovery", "attach", "submit", "files", "remove", "retire", "stop"])
        guard let saved = await copy.save(in: folder) else { preconditionFailure("lost large export") }
        let handle = try FileHandle(forReadingFrom: saved)
        defer { try? handle.close() }
        let end = try handle.seekToEnd()
        try handle.seek(toOffset: end - 1)
        let last = try handle.read(upToCount: 1)
        precondition(saved.pathExtension == "mkv" && end == length && last == Data([0]))
        print("PASS two sparse inputs and selected gap beyond the legacy limit, verified MKV saved after stop")
    }

    private static func volumeChecks(in folder: URL) async throws {
        let fm = FileManager.default
        let video = folder.appendingPathComponent("local.mp4")
        let urls = (0...32).map { folder.appendingPathComponent("part\($0).par2") }
        let packet = Data("PAR2\0PKT".utf8) + Data(count: 55)
        for (index, url) in urls.enumerated() {
            try (packet + Data([UInt8(index)])).write(to: url)
            precondition(chmod(url.path, 0o600) == 0)
        }
        precondition(UsenetDownloadRepair.volumeRequirements.contains("32 complete PAR2 files") &&
                     UsenetDownloadRepair.volumeRequirements.contains("512 MiB total"))
        for mode in ["pair", "full", "empty", "many", "duplicate", "original", "alias", "unprobed",
                     "legacy", "missing", "short", "malformed", "exact", "over", "denied", "unexpected",
                     "changed", "revoked", "corrupt", "intact"] {
            let fake = Fake(mode)
            var damaged = fake.movie
            if mode != "intact" { damaged[100] = 60 }
            try damaged.write(to: video)
            precondition(chmod(video.path, 0o600) == 0)
            var picked = Array(urls.prefix(mode == "full" ? 32 : 2))
            switch mode {
            case "empty": picked = []
            case "many": picked = urls
            case "duplicate": picked[1] = urls[0]
            case "original": picked[1] = video
            case "alias": picked[1] = folder.appendingPathComponent("./part0.par2")
            default: break
            }
            let last = urls[1]
            try (packet + Data([1])).write(to: last)
            if mode == "short" { try packet.write(to: last) }
            if mode == "malformed" { try Data(count: 64).write(to: last) }
            if mode == "exact" || mode == "over" {
                let file = try FileHandle(forWritingTo: last)
                let limit: UInt64 = 512 * 1024 * 1024
                try file.truncate(atOffset: limit - (mode == "exact" ? 64 : 63))
                try file.close()
            }
            let transform: ProtectedNzbControl.RecoverVolumes = { data, original, parts, output in
                fake.record("volumes")
                let body = try! JSONSerialization.jsonObject(with: data) as! [String: Any]
                precondition(body["version"] as? Int == 2 && body["requestedBytes"] as? Int == 128 &&
                             body["sha256"] as? String == fake.digest && body.count == 9)
                precondition(parts.count == (mode == "full" ? 32 : 2))
                precondition(Set([original, output] + parts).count == parts.count + 2)
                for (index, fd) in parts.enumerated() {
                    var byte: UInt8 = 0
                    precondition(fcntl(fd, F_GETFL) & O_ACCMODE == O_RDONLY && lseek(fd, 0, SEEK_CUR) == 0)
                    precondition(pread(fd, &byte, 1, 63) == 1 && Int(byte) == index)
                }
                if mode == "changed" { try! packet.write(to: last, options: .atomic) }
                if mode == "revoked" { fake.live.withLock { $0 = false } }
                var result = fake.movie
                if mode == "corrupt" { result[111] = 3 ^ 1 }
                let written = result.withUnsafeBytes { pwrite(output, $0.baseAddress!, $0.count, 0) }
                precondition(written == result.count)
                return mode == "denied" ? 0 : (mode == "unexpected" ? 2 : 1)
            }
            let service = UsenetDownloadRepair {
                ProtectedNzbControl(recovery: fake.repair, descriptors: { _, _, _, _ in
                    preconditionFailure("a PAR2 set cannot be retried as a single file")
                }, volumes: mode == "missing" ? nil : transform, call: fake.control)
            }
            let before = try fm.contentsOfDirectory(atPath: folder.path)
            let result = await service.repairFiles(link: "https://index.invalid/file", servers: ["nntps://recovery.invalid:563/1"],
                                                   selection: .init(fileIdx: 3), digest: fake.digest, original: video,
                                                   parity: picked, descriptors: mode != "legacy", volumes: mode != "unprobed",
                                                   scratch: folder, disk: { (128, 256) }, current: { fake.live.withLock { $0 } })
            let accepted = ["pair", "full", "exact"].contains(mode)
            if accepted {
                guard case .file(let verified)? = result else { preconditionFailure("lost volume set " + mode) }
                precondition(fake.calls == ["startRecovery", "attach", "submit", "volumes", "remove", "retire", "stop"])
                guard let saved = await verified.save(in: folder) else { preconditionFailure("missing verified copy") }
                let bytes = try Data(contentsOf: saved)
                precondition(bytes == fake.movie)
                try fm.removeItem(at: saved)
            } else {
                precondition(result == nil && !fake.calls.contains("solve"), mode)
                let attempted = ["denied", "unexpected", "changed", "revoked", "corrupt"].contains(mode)
                precondition(fake.calls.filter { $0 == "volumes" }.count == (attempted ? 1 : 0), mode)
                if ["empty", "many", "duplicate", "original", "unprobed", "legacy", "missing"].contains(mode) {
                    precondition(fake.calls.isEmpty, mode)
                }
            }
            let after = try fm.contentsOfDirectory(atPath: folder.path)
            precondition(Set(before) == Set(after), mode)
        }
        print("PASS ordered PAR2 sets, 2 and 32 descriptors, 512 MiB total, ownership, refusal and verified export")
    }

    private static func descriptorChecks(in root: URL) async throws {
        let gib: Int64 = 1024 * 1024 * 1024
        let limits: [(Int64, Int64?, Int64, Bool)] = [
            (2 * gib, nil, 6 * gib, true), (3 * gib, nil, 6 * gib, false),
            (3 * gib, 3 * gib, 6 * gib, true), (3 * gib, 3 * gib, 6 * gib - 1, false),
            (12, 0, 6 * gib, false), (3 * gib, 2 * gib, 6 * gib, false),
            (16 * gib, 16 * gib, 32 * gib, true), (16 * gib + 1, 17 * gib, 34 * gib, false)
        ]
        for (length, requested, free, allowed) in limits {
            let granted = UsenetDownloadRepair.fileAllowance(length) { (requested, free) }
            guard granted == (allowed ? free : nil) else {
                print("FAIL file repair storage allowance, length", length, "requested", requested.map(String.init) ?? "unset")
                exit(1)
            }
        }
        for term in ["default is 2 GiB", "up to 16 GiB", "zero limit disables repair", "512 MiB"] {
            precondition(UsenetDownloadRepair.fileRequirements.contains(term))
        }
        print("PASS 2 GiB default, saved 3 GiB, zero, free-space and absolute video limits")
        let files = FileManager.default
        let folder = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: folder) }
        try await largeFileCheck(in: folder)
        try await volumeChecks(in: folder)
        let original = folder.appendingPathComponent("video")
        let parity = folder.appendingPathComponent("parity")
        let alias = folder.appendingPathComponent("alias")
        let saved = folder.appendingPathComponent("Repaired copy.mp4")
        let packet = Data("PAR2\0PKT".utf8) + Data(count: 56)
        try packet.write(to: saved)
        for mode in ["legacy", "missing", "downgrade", "refused", "legacy-echo", "zero", "policy", "space", "late-limit", "healthy",
                     "already-valid", "wrong-format", "short", "bad-parity", "linked", "symlink", "reused",
                     "changed-video", "changed-packet", "writable", "revoked", "denied", "unexpected-status",
                     "corrupt", "short-output", "public-output", "remove", "save-retired", "save-interrupted",
                     "bad-folder", "hold-cancel", "hold-owner", "hold-save", "hold-save-owner", "success", "stop"] {
            let fake = Fake(mode)
            var damaged = fake.movie
            if mode != "already-valid" { damaged[124] = 99 }
            if mode == "wrong-format" { damaged[4] = 0 }
            try (mode == "short" ? Data(damaged.prefix(11)) : damaged).write(to: original)
            try (mode == "bad-parity" ? Data(count: 64) : packet).write(to: parity)
            precondition(chmod(original.path, mode == "writable" ? 0o622 : 0o600) == 0 && chmod(parity.path, 0o600) == 0)
            if mode == "linked" { try files.linkItem(at: original, to: alias) }
            if mode == "symlink" { try files.createSymbolicLink(at: alias, withDestinationURL: original) }
            defer { if mode == "linked" || mode == "symlink" { try? files.removeItem(at: alias) } }
            let release = DispatchSemaphore(value: 0)
            let held = mode == "hold-cancel" || mode == "hold-owner"
            let blockedSave = mode == "hold-save" || mode == "hold-save-owner"
            let transform: ProtectedNzbControl.RecoverDescriptors = { data, video, parts, output in
                fake.record("files")
                let fields = try! JSONSerialization.jsonObject(with: data) as! [String: Any]
                precondition(Set(fields.keys) == ["version", "runtime", "owner", "operationId", "key", "postHash",
                                                 "sha256", "requestedBytes", "freeBytes"])
                let operation = fields["operationId"] as! String
                precondition(operation == fake.operation.withLock { $0 } && UUID(uuidString: operation)?.uuidString.lowercased() == operation)
                precondition(fields["version"] as? Int == 2 && fields["runtime"] as? String == String(repeating: "1", count: 48)
                             && fields["owner"] as? String == String(repeating: "2", count: 16)
                             && fields["key"] as? String == fake.key && fields["postHash"] as? String == fake.post
                             && fields["sha256"] as? String == fake.digest
                             && fields["requestedBytes"] as? Int == 128 && fields["freeBytes"] as? Int == 256)
                precondition(Set([video, parts, output]).count == 3)
                for fd in [video, parts, output] {
                    var info = stat()
                    let flags = fcntl(fd, F_GETFL)
                    precondition(fstat(fd, &info) == 0 && info.st_mode & S_IFMT == S_IFREG && info.st_nlink == 1)
                    precondition(flags & O_ACCMODE == (fd == output ? O_RDWR : O_RDONLY) && flags & O_APPEND == 0)
                    precondition(lseek(fd, 0, SEEK_CUR) == 0)
                    if fd == output { precondition(info.st_size == 0 && info.st_mode & 0o777 == 0o600) }
                }
                if mode == "changed-video" { try! fake.movie.write(to: original, options: .atomic) }
                if mode == "changed-packet" { try! Data(repeating: 1, count: 64).write(to: parity) }
                if mode == "revoked" { fake.live.withLock { $0 = false } }
                if mode == "denied" { return 0 }
                if mode == "public-output" { precondition(fchmod(output, 0o644) == 0) }
                var result = fake.movie
                if mode == "corrupt" { result[124] = 99 }
                if mode == "short-output" { result.removeLast() }
                let written = result.withUnsafeBytes { pwrite(output, $0.baseAddress!, $0.count, 0) }
                precondition(written == result.count)
                if held {
                    fake.record("held")
                    precondition(release.wait(timeout: .now() + 10) == .success)
                }
                return mode == "unexpected-status" ? 2 : 1
            }
            let recovery = UsenetDownloadRepair {
                ProtectedNzbControl(recovery: fake.repair, descriptors: ["legacy", "missing"].contains(mode) ? nil : transform,
                                    call: fake.control)
            }
            let checks = OSAllocatedUnfairLock(initialState: 0)
            let remaining = OSAllocatedUnfairLock<Int?>(initialState: nil)
            let task = Task.detached(priority: .utility) {
                await recovery.repairFiles(
                    link: "https://index.invalid/file", servers: ["nntps://recovery.invalid:563/1"], selection: .init(fileIdx: 3),
                    digest: mode == "zero" ? String(repeating: "0", count: 64) : fake.digest,
                    original: mode == "symlink" ? alias : original, parity: mode == "reused" ? original : parity,
                    descriptors: mode != "legacy" && mode != "downgrade", scratch: folder,
                    disk: {
                        let read = checks.withLock { $0 += 1; return $0 }
                        if mode == "legacy" { return (nil, 4000) }
                        if mode == "policy" || (mode == "late-limit" && read >= 3) { return (127, 4000) }
                        return (128, mode == "space" ? 255 : 256)
                    }, current: {
                        guard fake.live.withLock({ $0 }) else { return false }
                        guard exporting else { return true }
                        let live = remaining.withLock { count in
                            guard let left = count else { return true }
                            count = left - 1
                            return left > 0
                        }
                        if !live && blockedSave {
                            fake.record("saving")
                            precondition(release.wait(timeout: .now() + 10) == .success)
                            return fake.live.withLock { $0 }
                        }
                        return live
                    })
            }
            if held {
                let timeout = ContinuousClock.now.advanced(by: .seconds(5))
                while !fake.calls.contains("held") && .now < timeout { try await Task.sleep(for: .milliseconds(5)) }
                precondition(fake.calls.contains("held"))
                if mode == "hold-cancel" { task.cancel() }
                else { fake.live.withLock { $0 = false } }
                while !fake.calls.contains("retire") && .now < timeout { try await Task.sleep(for: .milliseconds(5)) }
                let names = try files.contentsOfDirectory(atPath: folder.path)
                release.signal()
                precondition(fake.calls.contains("retire") && !names.contains { $0.hasPrefix(".vortx-repair-") },
                             "scratch outlived a retired native owner: " + mode)
            }
            let result = await task.value
            precondition(!fake.calls.contains("solve") || mode == "legacy", "descriptor rejection downgraded")
            if fake.calls.contains("startRecovery") {
                precondition(fake.descriptorLaunch.withLock { $0 } == (mode != "legacy"))
                if mode == "refused" { precondition(fake.calls == ["startRecovery"]) }
                else { precondition(fake.calls.last == "stop") }
                if mode == "legacy-echo" { precondition(fake.calls == ["startRecovery", "stop"]) }
            }
            if ["missing", "downgrade", "zero", "reused"].contains(mode) { precondition(fake.calls.isEmpty) }
            if ["policy", "space", "late-limit", "healthy", "already-valid", "wrong-format", "short", "bad-parity",
                "linked", "symlink", "writable"].contains(mode) { precondition(!fake.calls.contains("files")) }
            let before = try files.contentsOfDirectory(atPath: folder.path)
            precondition(!before.contains { $0.hasPrefix(".vortx-repair-") }, "named scratch survived " + mode)
            if mode == "legacy" {
                guard case .bytes(let copy)? = result else { preconditionFailure("legacy export unavailable") }
                precondition(copy.data == fake.movie)
            } else if ["success", "save-retired", "save-interrupted", "bad-folder"].contains(mode) || blockedSave {
                guard case .file(let copy)? = result else { preconditionFailure("verified export missing for " + mode) }
                precondition(fake.calls == ["startRecovery", "attach", "submit", "files", "remove", "retire", "stop"])
                if mode == "save-retired" { fake.live.withLock { $0 = false } }
                if mode == "save-interrupted" || blockedSave { remaining.withLock { $0 = 3 } }
                let save = Task.detached(priority: .utility) {
                    await $exporting.withValue(true) { await copy.save(in: mode == "bad-folder" ? original : folder) }
                }
                if blockedSave {
                    let deadline = ContinuousClock.now.advanced(by: .seconds(3))
                    while !fake.calls.contains("saving") && .now < deadline { try await Task.sleep(for: .milliseconds(5)) }
                    func hasDraft() throws -> Bool {
                        try files.contentsOfDirectory(atPath: folder.path).contains { $0.hasPrefix(".vortx-repair-") }
                    }
                    let started = try hasDraft()
                    precondition(started)
                    if mode == "hold-save" { save.cancel() }
                    else { fake.live.withLock { $0 = false } }
                    while try hasDraft() && .now < deadline { try await Task.sleep(for: .milliseconds(10)) }
                    let leaked = try hasDraft()
                    release.signal()
                    precondition(save.isCancelled == (mode == "hold-save"))
                    precondition(!leaked, "retired export kept a named copy while blocked: " + mode)
                    if mode == "hold-save-owner" {
                        print("PASS owner loss removed a blocked export draft without cancelling the save task")
                    }
                }
                let destination = await save.value
                if mode == "success" {
                    guard let destination else { preconditionFailure("missing copy") }
                    let bytes = try Data(contentsOf: destination)
                    precondition(destination != saved && destination.pathExtension == "mp4" && bytes == fake.movie)
                    try files.removeItem(at: destination)
                } else { precondition(destination == nil) }
                let again = await copy.save(in: folder)
                precondition(again == nil, "a single repair cannot release a second copy")
                let after = try files.contentsOfDirectory(atPath: folder.path)
                precondition(Set(before) == Set(after))
            } else { precondition(result == nil, "unsafe descriptor repair: " + mode) }
            let existing = try Data(contentsOf: saved)
            precondition(existing == packet, "overwrote an existing destination")
        }
        print("PASS descriptor repair preserves legacy admission, stable inputs, independent verification, owner and one-shot export")
    }

    private static func repairLinkChecks() {
        let link = "https://index.invalid/movie.nzb?part=1&sig=one"
        func selected(_ single: String?, _ multiple: [String]?) -> String? {
            UsenetDownloadRepair.singleRepairLink(singular: single, plural: multiple)
        }
        precondition(selected(link, nil) == link && selected(nil, [link]) == link)
        precondition(selected(link, [link]) == link && selected(nil, [link, link]) == link)
        precondition(selected(link, [link, link]) == link && selected(nil, []) == nil)
        for other in ["", "broken", "https://index.invalid/movie.nzb?part=1&sig=two",
                      "https://second.invalid/movie.nzb", "https://user@index.invalid/movie.nzb",
                      "http://index.invalid/movie.nzb", link + "#fragment", link + " "] {
            precondition(selected(link, [link, other]) == nil && selected(other, [link]) == nil)
            precondition(selected(nil, [link, other, link]) == nil)
        }
        precondition(selected("http://index.invalid/a", ["http://index.invalid/a"]) == nil)
        // Swift String equality treats these two different request paths as equivalent.
        let composed = "https://index.invalid/\u{e9}.nzb"
        let decomposed = "https://index.invalid/e\u{301}.nzb"
        precondition(composed == decomposed && selected(composed, [decomposed]) == nil)
        print("PASS repair accepts one exact HTTPS target even when repeated and refuses mixed mirrors")
    }

    static func run() async throws {
        await sessionChecks()
        if ProcessInfo.processInfo.arguments.contains("-stremiox-no-server") {
            print("PASS server disable prevents any local repair probe")
            return
        }
        repairLinkChecks()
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
        try await descriptorChecks(in: root)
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
